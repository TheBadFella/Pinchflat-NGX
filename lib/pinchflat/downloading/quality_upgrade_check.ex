defmodule Pinchflat.Downloading.QualityUpgradeCheck do
  @moduledoc """
  Checks whether a downloaded media item now has a better version available on
  YouTube under its media profile's resolution target and codec preferences, and
  queues a `quality_upgrade?` download if so.
  """

  require Logger

  alias Pinchflat.Downloading.DownloadError
  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Downloading.FormatDetails
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Downloading.QualityOptionBuilder
  alias Pinchflat.Media
  alias Pinchflat.MediaWatch.VersionComparison
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Metadata.MetadataFileHelpers
  alias Pinchflat.Repo
  alias Pinchflat.Settings.CodecPreferences
  alias Pinchflat.Sources
  alias Pinchflat.Sources.Source

  @doc """
  Checks a single downloaded media item for a better version and queues a
  re-download when one is found.

  Returns `:queued | :unchanged | :skipped | {:error, term()}`.
  """
  @spec check(MediaItem.t()) :: :queued | :unchanged | :skipped | {:error, term()}
  def check(%MediaItem{} = media_item) do
    media_item = Repo.preload(media_item, [:metadata, source: :media_profile])
    source = media_item.source
    profile = source.media_profile

    case target_height(profile) do
      nil ->
        :skipped

      target ->
        {video_pref, audio_pref} = QualityOptionBuilder.codec_preferences(profile)
        preferences = %{video: CodecPreferences.parse(video_pref), audio: CodecPreferences.parse(audio_pref)}
        do_check(media_item, source, target, preferences)
    end
  end

  @doc """
  Returns the integer target height for a media profile, or `nil` for audio-only.
  """
  @spec target_height(map()) :: pos_integer() | nil
  def target_height(%{preferred_resolution: :audio}), do: nil

  def target_height(%{preferred_resolution: resolution}) do
    {height, _} = resolution |> Atom.to_string() |> Integer.parse()
    height
  end

  defp do_check(media_item, source, target, preferences) do
    check_codecs? = preferences.video != [] or preferences.audio != []

    stored =
      if is_nil(media_item.video_height) or
           (check_codecs? and (is_nil(media_item.video_codec) or is_nil(media_item.audio_codec))),
         do: stored_format(media_item),
         else: %{}

    from_db_and_stored = %{
      video_height: media_item.video_height || stored[:video_height],
      video_codec: media_item.video_codec || stored[:video_codec],
      audio_codec: media_item.audio_codec || stored[:audio_codec]
    }

    {current, media_item} = maybe_backfill_probed_format(media_item, from_db_and_stored, check_codecs?)

    with height when is_integer(height) <- current.video_height,
         true <- height < target or (height == target and check_codecs?) do
      case fetch_formats(media_item, source) do
        {:ok, info} ->
          selected = FormatDetails.from_info(info)
          available = Map.take(selected, [:max_available_height, :available_video_codecs])
          Media.update_media_item(media_item, Map.merge(current, available))

          if better_format?(selected, current, target, preferences) do
            Logger.info("Re-downloading media item ##{media_item.id}: a closer quality match is now offered")

            case MediaDownloadWorker.kickoff_with_task(media_item, %{quality_upgrade?: true}) do
              {:ok, _} -> :queued
              {:error, :duplicate_job} -> :unchanged
              {:error, reason} -> {:error, reason}
            end
          else
            :unchanged
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      _ -> :skipped
    end
  end

  defp better_format?(selected, current, target, preferences) do
    height = selected.video_height

    is_integer(height) and height <= target and
      (height > current.video_height or
         (height == current.video_height and codec_upgrade?(current, selected, preferences)))
  end

  defp codec_upgrade?(current, selected, preferences) do
    comparisons = [
      compare_codec(:video, current.video_codec, selected.video_codec, preferences.video),
      compare_codec(:audio, current.audio_codec, selected.audio_codec, preferences.audio)
    ]

    :better in comparisons and :worse not in comparisons
  end

  defp compare_codec(_kind, _current, _selected, []), do: :unchanged
  defp compare_codec(_kind, nil, _selected, _preferences), do: :unchanged
  defp compare_codec(_kind, _current, nil, _preferences), do: :worse

  defp compare_codec(kind, current, selected, preferences) do
    families = Enum.map(preferences, &CodecPreferences.family(kind, &1))
    current_rank = Enum.find_index(families, &(&1 == CodecPreferences.family(kind, current))) || length(families)
    selected_rank = Enum.find_index(families, &(&1 == CodecPreferences.family(kind, selected))) || length(families)

    cond do
      selected_rank < current_rank -> :better
      selected_rank > current_rank -> :worse
      true -> :unchanged
    end
  end

  defp stored_format(%{metadata: %{metadata_filepath: path}}) when is_binary(path) do
    case File.exists?(path) && MetadataFileHelpers.read_compressed_metadata(path) do
      {:ok, info} -> FormatDetails.from_info(info)
      _ -> %{}
    end
  end

  defp stored_format(_media_item), do: %{}

  defp maybe_backfill_probed_format(media_item, current, check_codecs?) do
    missing? =
      is_nil(current.video_height) or
        (check_codecs? and (is_nil(current.video_codec) or is_nil(current.audio_codec)))

    if missing? and is_binary(media_item.media_filepath) do
      probed = probed_format(media_item.media_filepath)

      merged = %{
        video_height: current.video_height || probed[:video_height],
        video_codec: current.video_codec || probed[:video_codec],
        audio_codec: current.audio_codec || probed[:audio_codec]
      }

      new_attrs =
        [:video_height, :video_codec, :audio_codec]
        |> Enum.reject(&(not is_nil(Map.get(media_item, &1)) or is_nil(Map.get(merged, &1))))
        |> Map.new(&{&1, Map.get(merged, &1)})

      updated_item =
        case new_attrs do
          empty when map_size(empty) == 0 ->
            media_item

          attrs ->
            case Media.update_media_item(media_item, attrs) do
              {:ok, updated} -> updated
              _ -> media_item
            end
        end

      {merged, updated_item}
    else
      {current, media_item}
    end
  end

  defp probed_format(path) do
    case VersionComparison.probe(path) do
      {:ok, %{video: video, audio: audio}} ->
        %{
          video_height: if(is_integer(video["height"]), do: video["height"]),
          video_codec: non_empty_string(video["codec_name"]),
          audio_codec: non_empty_string(audio["codec_name"])
        }

      _ ->
        %{}
    end
  end

  defp non_empty_string(value) when is_binary(value) and value != "", do: value
  defp non_empty_string(_), do: nil

  defp fetch_formats(media_item, source) do
    template = "%(.{height,vcodec,acodec,formats})j"

    command_opts =
      [:simulate, :skip_download, :no_warnings, :ignore_no_formats_error] ++
        DownloadOptionBuilder.build_youtube_options_for(media_item) ++
        DownloadOptionBuilder.build_quality_options_for(media_item) ++
        DownloadOptionBuilder.build_config_file_options_for(media_item)

    with :ok <- QualityOptionBuilder.preflight(source.media_profile),
         {:ok, output} <- check_formats(source, media_item.original_url, command_opts, template),
         {:ok, %{"formats" => formats} = info} when is_list(formats) <- Phoenix.json_library().decode(output) do
      {:ok, info}
    else
      error ->
        Logger.warning("Could not check formats for media item ##{media_item.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp check_formats(source, url, command_opts, template) do
    cookie_compatible? = source.player_client not in Source.cookie_incompatible_player_clients()

    Sources.with_cookie_options(source, :downloading, [cookie_compatible?: cookie_compatible?], fn runner_opts ->
      case runner().run(url, :check_formats, command_opts, template, runner_opts) do
        {:error, message, _status} = error ->
          if cookie_compatible? and not runner_opts[:use_cookies] and Sources.use_cookies?(source, :error_recovery) and
               DownloadError.cookie_recoverable?(message) do
            runner().run(url, :check_formats, command_opts, template, Keyword.put(runner_opts, :use_cookies, true))
          else
            error
          end

        result ->
          result
      end
    end)
  end

  defp runner, do: Application.get_env(:pinchflat, :yt_dlp_runner)
end
