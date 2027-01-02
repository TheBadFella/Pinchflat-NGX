defmodule Pinchflat.Downloading.ReplacementGuard do
  @moduledoc """
  Decides whether a downloaded file may replace the readable file a media item
  already has. Runs after the download and before anything touches the active
  file or creates a Media Watch archive.
  """

  require Logger

  alias Pinchflat.Downloading.QualityComparison
  alias Pinchflat.Downloading.QualityOptionBuilder
  alias Pinchflat.Media
  alias Pinchflat.Media.DownloadState
  alias Pinchflat.MediaWatch
  alias Pinchflat.MediaWatch.Observation
  alias Pinchflat.MediaWatch.VersionComparison
  alias Pinchflat.Settings.CodecPreferences

  @doc """
  Checks the download described by `parsed_json` against the item's active file.
  The item must have `source.media_profile` preloaded. `replacement: :automatic`
  in `opts` also requires that the download is not worse or identical.

  Returns :ok | {:error, :invalid_replacement | :watch_hold | :replacement_discarded, String.t()}
  """
  def check(media_item, parsed_json, opts) do
    with :force_overwrites <- opts[:overwrite_behaviour],
         {:ok, current} <- probe(link_target(media_item.media_filepath)) do
      check_candidate(media_item, parsed_json, current, opts[:replacement])
    else
      # No readable active file, so there is nothing to protect.
      _ -> :ok
    end
  end

  @doc """
  Marks an automatic replacement as attempted, so the daily checks do not
  download the same discarded file again.

  Returns :ok
  """
  def record_discard(media_item, message) do
    Logger.info("media item ##{media_item.id}: #{message}")

    current = Media.get_media_item!(media_item.id)

    attrs =
      current
      |> DownloadState.transition(:success)
      |> Map.merge(%{last_error: nil, media_replacement_skipped_at: DateTime.truncate(DateTime.utc_now(), :second)})

    {:ok, _} = Media.update_media_item(current, attrs)
    :ok
  end

  defp check_candidate(media_item, parsed_json, current, replacement) do
    staged_path = parsed_json["filepath"]

    case probe(staged_path) do
      {:ok, candidate} ->
        watch = active_watch(media_item.id)

        cond do
          upstream_changed?(watch, parsed_json) ->
            hold(watch, parsed_json, replacement)

          replacement == :automatic ->
            check_quality(media_item, watch, {media_item.media_filepath, current}, {staged_path, candidate})

          true ->
            :ok
        end

      :error ->
        {:error, :invalid_replacement, "The downloaded file could not be read as media, so the current file was kept"}
    end
  end

  # The probe refuses symlinks, but a linked library file is still worth keeping.
  defp link_target(path) do
    case is_binary(path) && File.read_link(path) do
      {:ok, target} -> Path.expand(target, Path.dirname(path))
      _ -> path
    end
  end

  defp probe(path) do
    case VersionComparison.probe(path) do
      {:ok, %{video: video, audio: audio} = probe} when map_size(video) > 0 or map_size(audio) > 0 -> {:ok, probe}
      _ -> :error
    end
  end

  defp active_watch(media_item_id) do
    if MediaWatch.watched?(media_item_id), do: MediaWatch.get_watch_for_media_item(media_item_id)
  end

  # Compares what YouTube reports now with what the watch accepted. The probed
  # file is no use here: SponsorBlock removal makes it shorter.
  defp upstream_changed?(nil, _parsed_json), do: false

  defp upstream_changed?(watch, parsed_json) do
    accepted = watch.confirmed_upstream_duration_seconds || watch.baseline_upstream_duration_seconds

    Observation.duration_changed?(accepted, upstream_duration(parsed_json))
  end

  defp upstream_duration(%{"duration" => duration}) when is_number(duration), do: round(duration)
  defp upstream_duration(_), do: nil

  defp hold(watch, parsed_json, replacement) do
    message =
      "Media Watch kept the current file because the video's length changed on YouTube " <>
        "(now #{upstream_duration(parsed_json)} seconds)."

    case watch.current_visibility || watch.baseline_visibility do
      # Without a visibility the observation counts as unchanged, which would
      # record a healthy check. Leave the watch alone.
      nil when replacement == :automatic ->
        {:error, :replacement_discarded, message}

      nil ->
        {:error, :watch_hold, message}

      visibility ->
        record_length_change(watch, visibility, parsed_json)
        {:error, :watch_hold, message}
    end
  end

  defp record_length_change(watch, visibility, parsed_json) do
    observation = %Observation{
      backend: :yt_dlp,
      observed_at: DateTime.truncate(DateTime.utc_now(), :second),
      availability: if(visibility == "unlisted", do: :unlisted, else: :public),
      duration_seconds: upstream_duration(parsed_json),
      livestream: false
    }

    with {:error, reason} <- MediaWatch.record_observation(watch, observation) do
      Logger.warning("could not record the length change for watch ##{watch.id}: #{inspect(reason)}")
    end
  end

  defp check_quality(media_item, watch, {current_path, current}, {staged_path, candidate}) do
    case VersionComparison.classify(current_path, staged_path, current, candidate) do
      :identical_bytes ->
        discard("the download is identical to it")

      :equivalent_streams ->
        # Unwatched items still take it: a redownload also brings new
        # SponsorBlock marks and sidecars.
        if watch, do: discard("the download has the same video and audio"), else: :ok

      :different ->
        case QualityComparison.compare(candidate, current, preferences(media_item.source.media_profile)) do
          :downgrade -> discard("the download is lower quality")
          :different_media -> discard("the download is a different kind of media")
          _ -> :ok
        end
    end
  end

  defp discard(reason), do: {:error, :replacement_discarded, "Kept the current file because #{reason}"}

  defp preferences(profile) do
    {video, audio} = QualityOptionBuilder.codec_preferences(profile)

    [
      video_preferences: CodecPreferences.parse(video),
      audio_preferences: CodecPreferences.parse(audio),
      prefer_hdr: profile.prefer_hdr
    ]
  end
end
