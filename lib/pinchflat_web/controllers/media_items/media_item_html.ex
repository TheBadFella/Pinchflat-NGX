defmodule PinchflatWeb.MediaItems.MediaItemHTML do
  use PinchflatWeb, :html

  alias PinchflatWeb.Helpers.MediaCleanupHelpers

  embed_templates "media_item_html/*"

  @doc """
  Renders a media item form.
  """
  attr :changeset, Ecto.Changeset, required: true
  attr :action, :string, required: true
  attr :yt_dlp_options, :string, default: ""
  attr :yt_dlp_options_version, :any, default: :missing
  attr :yt_dlp_options_present, :boolean, default: false
  attr :yt_dlp_options_readable, :boolean, default: true
  attr :yt_dlp_options_clearable, :boolean, default: false
  attr :yt_dlp_options_inherited, :map, default: %{}
  attr :yt_dlp_options_profile_presence, :map, default: %{}
  attr :yt_dlp_error, :string, default: nil

  def media_item_form(assigns)

  @doc """
  Describes the downloaded file's resolution and codecs, such as "1080p, avc1 video, opus audio".
  Returns nil when the download recorded no format details.
  """
  def downloaded_format(media_item) do
    [
      media_item.video_height && "#{media_item.video_height}p",
      media_item.video_codec && "#{codec_family(media_item.video_codec)} video",
      media_item.audio_codec && "#{codec_family(media_item.audio_codec)} audio"
    ]
    |> join_present()
  end

  @doc """
  Describes the best resolution and video codecs YouTube offered when the item
  was downloaded or last checked. Returns nil when unknown.
  """
  def offered_format(media_item) do
    [
      media_item.max_available_height && "up to #{media_item.max_available_height}p",
      media_item.available_video_codecs &&
        "video codecs #{String.replace(media_item.available_video_codecs, ",", ", ")}"
    ]
    |> join_present()
  end

  defp codec_family(codec), do: codec |> String.split(".") |> hd()

  defp join_present(parts) do
    case Enum.filter(parts, &is_binary/1) do
      [] -> nil
      present -> Enum.join(present, ", ")
    end
  end

  def media_file_exists?(media_item) do
    !!media_item.media_filepath and File.exists?(media_item.media_filepath)
  end

  @doc """
  Labels the last observed remote visibility without implying deletion when the
  remote state was never established.
  """
  def watch_visibility_label(nil), do: "not observed yet"
  def watch_visibility_label("public"), do: "public"
  def watch_visibility_label("unlisted"), do: "unlisted"
  def watch_visibility_label("private"), do: "private"
  def watch_visibility_label("unavailable"), do: "unavailable or removed"
  def watch_visibility_label("unknown"), do: "unknown"
  def watch_visibility_label(other), do: to_string(other)

  @doc """
  Labels the confirmation state as distinct from a media download failure.
  """
  def watch_change_label("confirmed"), do: "confirmed change"
  def watch_change_label("suspected"), do: "suspected change"
  def watch_change_label(_state), do: "no change confirmed"

  @doc """
  Returns a clear explanation of why automatic replacement is blocked.
  """
  def watch_hold_explanation(%{confirmed_state: "confirmed", suspected_kind: "duration"} = watch)
      when not is_nil(watch.baseline_upstream_duration_seconds) and
             not is_nil(watch.confirmed_upstream_duration_seconds) do
    "Upstream video duration changed from #{watch.baseline_upstream_duration_seconds}s to #{watch.confirmed_upstream_duration_seconds}s. Automatic replacement is blocked so the modified video does not overwrite your original file."
  end

  def watch_hold_explanation(%{confirmed_state: "confirmed", suspected_kind: "duration"}) do
    "Upstream video duration changed. Automatic replacement is blocked so the modified video does not overwrite your original file."
  end

  def watch_hold_explanation(%{confirmed_state: "confirmed", suspected_kind: "restored"} = watch) do
    "Video visibility was restored to #{watch_visibility_label(watch.current_visibility)}. Automatic replacement is blocked to protect the original file."
  end

  def watch_hold_explanation(%{confirmed_state: "confirmed", suspected_kind: "unlisted"}) do
    "Video visibility was changed to unlisted. Automatic replacement is blocked to protect the original file."
  end

  def watch_hold_explanation(%{confirmed_state: "confirmed", suspected_kind: "unavailable"}) do
    "Video is unavailable or set to private upstream. Automatic replacement is blocked to protect the original file."
  end

  def watch_hold_explanation(%{confirmed_state: "confirmed"} = watch) when is_binary(watch.suspected_kind) do
    "A change (#{watch.suspected_kind}) to this video has been confirmed. Automatic replacement is blocked to protect the original file."
  end

  def watch_hold_explanation(%{confirmed_state: "suspected"} = watch) when is_binary(watch.suspected_kind) do
    "A potential change (#{watch.suspected_kind}) was detected and is awaiting confirmation. Automatic replacement is blocked."
  end

  def watch_hold_explanation(_watch) do
    "Automatic replacement is blocked to protect the original."
  end

  @doc """
  Formats duration delta between current and baseline.
  """
  def watch_duration_delta(nil, _baseline), do: nil
  def watch_duration_delta(_current, nil), do: nil
  def watch_duration_delta(current, baseline) when current == baseline, do: nil
  def watch_duration_delta(current, baseline) when current > baseline, do: "+#{current - baseline}s"
  def watch_duration_delta(current, baseline) when current < baseline, do: "-#{baseline - current}s"

  @doc """
  Returns a human-readable label for a watch transition event kind.
  """
  def watch_event_label("duration"), do: "Duration edited"
  def watch_event_label("restored"), do: "Visibility restored to public"
  def watch_event_label("visibility"), do: "Visibility changed"
  def watch_event_label("unavailable"), do: "Video unavailable or private"
  def watch_event_label("original_promoted"), do: "Current version protected"
  def watch_event_label("saved_version_removed"), do: "Saved version removed"
  def watch_event_label(kind), do: "Event: #{kind}"

  @doc """
  Summarizes the transition values of a watch event.
  """
  def watch_event_summary(%{kind: "duration"} = event), do: "#{event.old_value}s → #{event.new_value}s"
  def watch_event_summary(%{kind: "restored"} = event), do: "#{event.old_value} → #{event.new_value}"
  def watch_event_summary(%{kind: "original_promoted"}), do: "A verified copy of the current file was saved"

  def watch_event_summary(%{kind: "saved_version_removed"}),
    do: "The saved copy was deleted. The current file and watch protection were kept."

  def watch_event_summary(%{old_value: old_val, new_value: new_val}) when not is_nil(old_val) and not is_nil(new_val),
    do: "#{old_val} → #{new_val}"

  def watch_event_summary(%{new_value: new_val}) when not is_nil(new_val), do: "#{new_val}"
  def watch_event_summary(_event), do: ""

  @doc """
  Returns theme badge classes for an alert delivery state.
  """
  def watch_delivery_badge_class("sent"), do: "bg-theme-success/20 text-theme-success border border-theme-success/30"
  def watch_delivery_badge_class("pending"), do: "bg-theme-warning/20 text-theme-warning border border-theme-warning/30"
  def watch_delivery_badge_class("failed"), do: "bg-theme-danger/20 text-theme-danger border border-theme-danger/30"
  def watch_delivery_badge_class("skipped"), do: "bg-theme-surface-accent text-theme-on-surface-muted"
  def watch_delivery_badge_class(_state), do: "bg-theme-surface-accent text-theme-on-surface"

  defdelegate saved_version?(watch), to: Pinchflat.MediaWatch

  @doc "Names the saved copy: the first download, a protected choice or an earlier version."
  def saved_version_label(%{archive_kind: "protected"}), do: "Protected version"
  def saved_version_label(%{archive_kind: "previous"}), do: "Saved previous version"
  def saved_version_label(_watch), do: "Saved original"

  def saved_version_short_label(%{archive_kind: "protected"}), do: "protected version"
  def saved_version_short_label(%{archive_kind: "previous"}), do: "previous version"
  def saved_version_short_label(_watch), do: "original"

  @doc """
  Whether the saved media file is byte-identical to the current one Pinchflat
  recorded. Reads only recorded digests, never file contents.
  """
  def identical_copies?(%{approved_active_files: approved}, {:ok, %{entries: entries}}) do
    saved = Enum.find(entries, &(&1["role"] == "media"))

    saved != nil and
      approved
      |> Map.delete("first")
      |> Enum.any?(fn {_index, file} -> file["role"] == "media" and file["sha256"] == saved["sha256"] end)
  end

  def identical_copies?(_watch, _summary), do: false

  @doc """
  States how the saved copy relates to the current file. A comparison the user
  ran wins; otherwise only recorded digests are used.
  """
  def version_case(media_item, watch, summary, comparison) do
    cond do
      !(media_item.media_filepath && File.regular?(media_item.media_filepath)) ->
        "The current file is missing or unreadable. Only the saved copy can be verified."

      match?({:ok, %{status: :equivalent_streams}}, comparison) ->
        "Technically equivalent copies: the file contents differ, but the compared streams match."

      match?({:ok, %{status: :different}}, comparison) ->
        "Different versions: the saved copy differs from the current file."

      match?({:ok, %{status: :identical_bytes}}, comparison) or identical_copies?(watch, summary) ->
        "Identical copies: the saved copy matches the current file Pinchflat recorded."

      true ->
        "Two copies are kept with different file contents. Compare versions to see whether they are " <>
          "technically equivalent or different."
    end
  end

  @doc "Explains why the saved version cannot be removed right now."
  def removal_refusal(:no_saved_version), do: "There is no saved version to remove."
  def removal_refusal(:watch_guard_unapproved), do: "Changes to watched files are disabled in this installation."
  def removal_refusal(:legacy_migration_pending), do: "Finish the migration review before removing saved files."

  def removal_refusal(:watch_hold),
    do: "The saved version cannot be removed while a change to the video is suspected or confirmed."

  def removal_refusal(:replacement_in_progress), do: "A replacement of this video is in progress or needs recovery."
  def removal_refusal(:restore_in_progress), do: "A restore of this video is queued, in progress or needs recovery."

  def removal_refusal(reason) when reason in [:operation_in_progress, :lease_busy],
    do: "Another watch operation is running for this video. Try again shortly."

  def removal_refusal(:current_file_unavailable),
    do: "The current file is missing or unreadable, so the saved version may be the only copy."

  def removal_refusal(:stale_confirmation),
    do: "The confirmation has expired or the saved version has changed. Review the details and try again."

  def removal_refusal(_reason), do: "The saved version could not be removed. Check the application logs."

  def watch_archive_summary({:ok, %{bytes: bytes, manifest_path: path}}) do
    %{bytes: bytes, manifest_path: path}
  end

  def watch_archive_summary(%{bytes: bytes, manifest_path: path}) do
    %{bytes: bytes, manifest_path: path}
  end

  def watch_archive_summary(_summary), do: nil

  def watch_archive_download_label("thumbnail"), do: "Download thumbnail"
  def watch_archive_download_label("metadata"), do: "Download metadata"
  def watch_archive_download_label("nfo"), do: "Download NFO file"
  def watch_archive_download_label("internal-thumbnail"), do: "Download cached thumbnail"
  def watch_archive_download_label("internal-metadata"), do: "Download cached metadata"
  def watch_archive_download_label("subtitle-" <> language), do: "Download subtitles (#{language})"
  def watch_archive_download_label(_role), do: "Download associated file"

  def media_type(media_item) do
    case Path.extname(media_item.media_filepath) do
      ext when ext in [".mp4", ".webm", ".mkv"] -> :video
      ext when ext in [".mp3", ".m4a", ".opus"] -> :audio
      _ -> :unknown
    end
  end

  @doc """
  Formats a DateTime according to the user's timezone defined in Compose/system environment,
  falling back to UTC.
  """
  def format_watch_timestamp(datetime, format \\ "%Y-%m-%d %H:%M:%S")
  def format_watch_timestamp(nil, _format), do: "-"

  def format_watch_timestamp(%DateTime{} = dt, format) do
    tz = Application.get_env(:pinchflat, :timezone) || "UTC"

    shifted =
      case DateTime.shift_zone(dt, tz) do
        {:ok, shifted} -> shifted
        _ -> dt
      end

    Calendar.strftime(shifted, format)
  end

  def format_watch_timestamp(%NaiveDateTime{} = ndt, format) do
    ndt
    |> DateTime.from_naive!("Etc/UTC")
    |> format_watch_timestamp(format)
  end
end
