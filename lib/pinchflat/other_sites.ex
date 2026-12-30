defmodule Pinchflat.OtherSites do
  @moduledoc "Experimental inspection and one-off downloads from other yt-dlp sites."

  alias Pinchflat.OtherSites.SiteCookies
  alias Pinchflat.Profiles.MediaProfile
  alias Pinchflat.Repo
  alias Pinchflat.SlowIndexing.MediaCollectionIndexingWorker
  alias Pinchflat.Sources.Source
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.YoutubeBrowser.Intake

  @inspection_template "%(.{_type,id,title,extractor_key,webpage_url,channel,uploader,duration,upload_date,timestamp,thumbnail,formats})j"

  @doc "Validates a media URL. Returns {:ok, url} | {:error, reason}."
  def validate_url(url) when is_binary(url) do
    url = String.trim(url)

    with true <- byte_size(url) <= 2048,
         {:ok, uri} <- URI.new(url) do
      cond do
        uri.scheme not in ["https", "http"] or not is_binary(uri.host) or uri.host == "" ->
          {:error, :invalid_url}

        uri.userinfo != nil ->
          {:error, :credentials_in_url}

        String.downcase(uri.host) in ~w(youtube.com www.youtube.com m.youtube.com music.youtube.com youtu.be) ->
          {:error, :youtube_url}

        true ->
          uri = %{uri | host: String.downcase(uri.host), fragment: nil}
          {:ok, URI.to_string(normalize_site_path(uri))}
      end
    else
      false -> {:error, :url_too_long}
      _ -> {:error, :invalid_url}
    end
  end

  def validate_url(_), do: {:error, :invalid_url}

  # yt-dlp only recognises Bilibili videos without the English site's /en prefix
  defp normalize_site_path(%URI{host: host, path: "/en/video/" <> rest} = uri)
       when host in ["bilibili.com", "www.bilibili.com"],
       do: %{uri | path: "/video/" <> rest}

  defp normalize_site_path(uri), do: uri

  @doc "Fetches a single video's details without downloading it. Returns {:ok, map} | {:error, reason}."
  def inspect_url(url, site \\ nil) do
    with {:ok, url} <- validate_url(url),
         {:ok, cookie_site} <- normalize_site_arg(site) do
      inspect_valid_url(url, cookie_site)
    end
  end

  @doc "Queues a previously inspected video. Returns {:ok, source} | {:error, reason}."
  def download(preview, profile_id, site \\ nil)

  def download(preview, profile_id, site) when is_integer(profile_id) do
    with false <- Intake.migration_hold_active?(),
         %MediaProfile{marked_for_deletion_at: nil} <- Repo.get(MediaProfile, profile_id),
         {:ok, url} <- validate_url(preview.url),
         {:ok, cookie_site} <- normalize_site_arg(site),
         true <- preview.downloadable? do
      # Site and host qualify IDs: PeerTube IDs, for example, belong to an instance.
      identity =
        "yt-dlp:" <>
          Base.encode16(:crypto.hash(:sha256, "#{preview.site}:#{URI.parse(url).host}:#{preview.id}"), case: :lower)

      Repo.transaction(fn ->
        if Intake.migration_hold_active?(), do: Repo.rollback(:migration_hold_active)

        case Repo.get_by(Source, collection_id: identity, media_profile_id: profile_id) do
          %Source{} = source -> Repo.rollback({:already_added, source})
          nil -> :ok
        end

        source =
          %Source{}
          |> Source.changeset(
            %{
              collection_type: :video,
              collection_id: identity,
              collection_name: preview.title,
              custom_name: preview.title,
              original_url: url,
              media_profile_id: profile_id,
              index_frequency_minutes: 0,
              fast_index: false,
              cookie_behaviour: :disabled,
              cookie_site: cookie_site
            },
            :pre_insert
          )
          |> Repo.insert()
          |> case do
            {:ok, source} -> source
            {:error, reason} -> Repo.rollback(reason)
          end

        case MediaCollectionIndexingWorker.kickoff_with_task(source) do
          {:ok, _} -> source
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    else
      true -> {:error, :migration_hold_active}
      nil -> {:error, :invalid_profile}
      false -> {:error, :missing_date}
      {:error, _} = error -> error
      %MediaProfile{} -> {:error, :invalid_profile}
    end
  end

  def download(_, _, _), do: {:error, :invalid_profile}

  defp inspect_valid_url(url, cookie_site) do
    output_filepath = FilesystemUtils.generate_metadata_tmpfile(:json)

    try do
      # --no-playlist does not reject collection URLs. Inspect their container with zero entries.
      opts = [
        :simulate,
        :skip_download,
        :no_playlist,
        :flat_playlist,
        {:playlist_items, 0},
        {:print_to_file, "playlist:" <> @inspection_template},
        output_filepath,
        {:socket_timeout, 20},
        {:retries, 1}
      ]

      base_runner_opts = [output_filepath: output_filepath, skip_sleep_interval: true]

      with {:ok, output} <-
             SiteCookies.with_runner_options(cookie_site, base_runner_opts, fn runner_opts ->
               runner().run(url, :inspect_url, opts, @inspection_template, runner_opts)
             end),
           {:ok, metadata} <- Jason.decode(output),
           {:ok, preview} <- preview(metadata, url) do
        {:ok, preview}
      else
        {:error, reason} when is_atom(reason) -> {:error, reason}
        _ -> {:error, :fetch_failed}
      end
    after
      File.rm(output_filepath)
    end
  end

  defp normalize_site_arg(nil), do: {:ok, nil}

  defp normalize_site_arg(site) when is_binary(site) do
    normalized = site |> String.trim() |> String.downcase()

    cond do
      normalized == "" -> {:ok, nil}
      SiteCookies.valid_site?(normalized) -> {:ok, normalized}
      true -> {:error, :invalid_site}
    end
  end

  defp normalize_site_arg(_), do: {:error, :invalid_site}

  defp preview(%{"id" => id, "extractor_key" => site, "formats" => [_ | _]} = data, url)
       when is_binary(id) and id != "" and is_binary(site) do
    if data["_type"] in [nil, "video"] do
      date = publication_date(data)

      {:ok,
       %{
         id: id,
         site: site,
         url: url,
         title: nonempty(data["title"]) || id,
         creator: nonempty(data["channel"]) || nonempty(data["uploader"]),
         duration: if(is_number(data["duration"]), do: round(data["duration"])),
         upload_date: date,
         thumbnail: image_url(data["thumbnail"]),
         downloadable?: not is_nil(date)
       }}
    else
      {:error, :collection_url}
    end
  end

  defp preview(_, _), do: {:error, :collection_url}
  defp nonempty(value) when is_binary(value) and value != "", do: value
  defp nonempty(_), do: nil

  defp publication_date(%{"timestamp" => timestamp}) when is_number(timestamp) do
    case DateTime.from_unix(trunc(timestamp)) do
      {:ok, date} -> date |> DateTime.to_date() |> Date.to_iso8601()
      _ -> nil
    end
  end

  defp publication_date(%{"upload_date" => <<year::binary-size(4), month::binary-size(2), day::binary-size(2)>>}) do
    case Date.from_iso8601("#{year}-#{month}-#{day}") do
      {:ok, date} -> Date.to_iso8601(date)
      _ -> nil
    end
  end

  defp publication_date(_), do: nil

  defp image_url(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil}} when scheme in ["http", "https"] and is_binary(host) -> url
      _ -> nil
    end
  end

  defp image_url(_), do: nil
  defp runner, do: Application.fetch_env!(:pinchflat, :yt_dlp_runner)
end
