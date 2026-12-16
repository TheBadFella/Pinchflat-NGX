defmodule Pinchflat.Downloading.WaybackRecovery do
  @moduledoc "Opt-in recovery for indexed YouTube videos explicitly reported removed."

  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Metadata.MetadataFileHelpers
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.YtDlp.Media

  @youtube_hosts ~w(youtube.com www.youtube.com m.youtube.com music.youtube.com youtu.be)
  @removal_messages ["this video has been removed by the uploader", "video has been removed for violating"]
  @download_flags ~w(output format format_sort remux_video extract_audio audio_format audio_quality embed_metadata
    write_info_json clean_info_json no_progress parse_metadata)a
  @format_fields ~w(url format_id ext protocol width height fps tbr vbr abr vcodec acodec filesize filesize_approx)
  @request_flags [:ignore_config, :no_playlist, socket_timeout: 10, retries: 1, extractor_retries: 1]

  @doc "Checks whether an indexed item is eligible for a first download from the archive."
  def eligible?(%MediaItem{media_filepath: nil, media_downloaded_at: nil, uploaded_at: %DateTime{}} = item) do
    Application.get_env(:pinchflat, :wayback_fallback_enabled) == true and
      is_binary(item.media_id) and Regex.match?(~r/\A[A-Za-z0-9_-]{11}\z/, item.media_id) and
      is_binary(item.original_url) and youtube_url?(item.original_url, item.media_id)
  end

  def eligible?(_), do: false

  @doc "Recognizes definitive removal messages without treating access or connectivity errors as removal."
  def removed?(message) when is_binary(message) do
    String.contains?(String.downcase(message), @removal_messages)
  end

  def removed?(_), do: false

  @doc "Identifies temporary archive network and service errors reported by yt-dlp."
  def temporarily_unavailable?(message) when is_binary(message) do
    message = String.downcase(message)

    String.contains?(message, ["timed out", "too many requests", "http error 429", "temporary failure"]) or
      Regex.match?(~r/http error 5[0-9]{2}/, message)
  end

  def temporarily_unavailable?(_), do: false

  @doc "Downloads a validated capture with existing library identity and no YouTube credentials."
  def download(item, options) do
    url = "https://web.archive.org/web/2oe_/http://wayback-fakeurl.archive.org/yt/#{item.media_id}"

    with {:ok, info} <- inspect_capture(url, item.media_id),
         {:ok, download_opts} <- DownloadOptionBuilder.build(item, options) do
      download_capture(url, info, item, download_opts, options)
    end
  end

  defp youtube_url?(url, id) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, path: path, query: query}} when host in @youtube_hosts ->
        case {host, path} do
          {"youtu.be", "/" <> found} -> found == id
          {_, "/watch"} -> URI.decode_query(query || "")["v"] == id
          {_, "/shorts/" <> found} -> found == id
          {_, "/live/" <> found} -> found == id
          _ -> false
        end

      _ ->
        false
    end
  end

  defp inspect_capture(url, id) do
    runner = Application.fetch_env!(:pinchflat, :yt_dlp_runner)

    with {:ok, output} <-
           runner.run(url, :inspect_wayback_capture, [:simulate, :skip_download] ++ @request_flags, "%()j",
             isolated_config: true
           ),
         {:ok, %{"id" => ^id, "extractor_key" => "YoutubeWebArchive", "formats" => [_ | _] = formats} = data} <-
           Jason.decode(output),
         safe_formats when safe_formats != [] <- Enum.filter(formats, &archive_format?/1) do
      {:ok,
       data
       |> Map.take([
         "id",
         "extractor_key",
         "extractor",
         "duration",
         "description",
         "webpage_url",
         "channel",
         "channel_id",
         "uploader",
         "uploader_id",
         "ext",
         "title"
       ])
       |> Map.put("formats", Enum.map(safe_formats, &Map.take(&1, @format_fields)))}
    else
      {:error, _, _} = error -> error
      _ -> {:error, "No supported archived stream", 1}
    end
  end

  defp archive_format?(%{"url" => url, "protocol" => protocol})
       when is_binary(url) and protocol in ["http", "https"] do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: "web.archive.org", userinfo: nil, port: port}}
      when (scheme == "https" and port == 443) or (scheme == "http" and port == 80) ->
        true

      _ ->
        false
    end
  end

  defp archive_format?(_), do: false

  defp download_capture(url, info, item, download_opts, options) do
    info_path = FilesystemUtils.generate_metadata_tmpfile(:json)
    upload_date = Calendar.strftime(item.uploaded_at, "%Y%m%d")

    identity = %{
      "title" => item.title,
      "upload_date" => upload_date,
      "channel_id" => item.channel_id || info["channel_id"],
      "channel" => channel_name(item, info),
      "original_url" => item.original_url,
      "playlist_index" => item.playlist_index
    }

    info = info |> Map.merge(identity) |> Map.put("original_url", url)
    opts = Enum.filter(download_opts, fn opt -> option_name(opt) in @download_flags end)
    runner_opts = [isolated_config: true] ++ Keyword.take(options, [:progress_handler])

    try do
      with :ok <- File.write(info_path, Jason.encode!(info)),
           {:ok, %{"filepath" => path} = result} when is_binary(path) <-
             Media.download(
               url,
               @request_flags ++ [:no_force_overwrites, load_info_json: info_path] ++ opts,
               runner_opts
             ),
           {:ok, thumbnail} <- existing_or_local_thumbnail(item, path) do
        {:ok,
         result
         |> Map.merge(identity)
         |> Map.put("pinchflat_wayback_url", url)
         |> Map.put("pinchflat_wayback_thumbnail", thumbnail)}
      end
    after
      File.rm(info_path)
    end
  end

  defp existing_or_local_thumbnail(%{metadata: %{thumbnail_filepath: thumbnail}} = item, path)
       when is_binary(thumbnail) do
    if File.regular?(thumbnail), do: {:ok, thumbnail}, else: MetadataFileHelpers.store_local_thumbnail_for(item, path)
  end

  defp existing_or_local_thumbnail(item, path), do: MetadataFileHelpers.store_local_thumbnail_for(item, path)

  defp option_name({name, _value}), do: name
  defp option_name(name), do: name

  defp channel_name(%{source: %{collection_type: :channel, collection_name: name}}, _info), do: name
  defp channel_name(_item, info), do: info["channel"] || info["uploader"]
end
