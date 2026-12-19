defmodule Pinchflat.Media.SubtitleAvailability do
  @moduledoc """
  Tracks remote subtitle availability per media item against the media profile's
  subtitle preferences, so reconciliation does not repeatedly propose backfills
  for videos confirmed to have no matching subtitles.
  """

  alias Pinchflat.Media
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Profiles.MediaProfile
  alias Pinchflat.Sources.Source

  @default_recheck_interval_days 30

  @doc """
  Returns the configured recheck interval in days for confirmed-unavailable subtitles.
  """
  def recheck_interval_days do
    Application.get_env(:pinchflat, :subtitle_recheck_interval_days, @default_recheck_interval_days)
  end

  @doc """
  Computes a stable fingerprint for the profile settings that determine which
  remote subtitles match.
  """
  def preferences_fingerprint(%MediaProfile{} = profile) do
    data =
      :erlang.term_to_binary({
        profile.download_subs == true,
        profile.download_auto_subs == true,
        normalize_sub_langs(profile.sub_langs)
      })

    :crypto.hash(:sha256, data)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Returns `true` when the item was confirmed to have no matching subtitles for the
  given profile's current subtitle preferences within the recheck interval.
  """
  def confirmed_unavailable?(media_item, profile, now \\ DateTime.utc_now())

  def confirmed_unavailable?(
        %MediaItem{
          subtitle_availability: :none_matching,
          subtitle_checked_at: %DateTime{} = checked_at,
          subtitle_preferences_fingerprint: stored_fingerprint
        },
        %MediaProfile{} = profile,
        %DateTime{} = now
      ) do
    stored_fingerprint == preferences_fingerprint(profile) and
      DateTime.compare(DateTime.add(checked_at, recheck_interval_days(), :day), now) == :gt
  end

  def confirmed_unavailable?(_media_item, _profile, _now), do: false

  @doc """
  Returns a human-readable status atom for UI display:

    * `:local` - local subtitle files are recorded
    * `:disabled` - per-video subtitle fetching is disabled
    * `:archived` - source is archived (no remote backfill)
    * `:unavailable` - video is permanently unavailable
    * `:none_matching` - last check confirmed no matching subtitles for current preferences
    * `:unknown` - not yet checked for current preferences, or last check errored
  """
  def status_for(%MediaItem{} = media_item, %Source{} = source, %MediaProfile{} = profile, now \\ DateTime.utc_now()) do
    cond do
      media_item.subtitle_filepaths not in [nil, []] ->
        :local

      media_item.disable_subtitle_fetching ->
        :disabled

      not is_nil(source.archived_at) ->
        :archived

      not is_nil(media_item.unavailable_at) ->
        :unavailable

      confirmed_unavailable?(media_item, profile, now) ->
        :none_matching

      true ->
        :unknown
    end
  end

  @doc """
  Persists the result of a remote subtitle check (`:available`, `:none_matching`, or `:unknown`).
  Temporary network/auth errors should record `:unknown` so they are never treated as
  confirmed unavailability.
  """
  def record_check_result(%MediaItem{} = media_item, %MediaProfile{} = profile, result)
      when result in [:available, :none_matching, :unknown] do
    attrs = %{
      subtitle_availability: result,
      subtitle_checked_at: DateTime.utc_now() |> DateTime.truncate(:second),
      subtitle_preferences_fingerprint: preferences_fingerprint(profile)
    }

    Media.update_media_item(media_item, attrs)
  end

  @doc """
  Returns a concise human-readable detail explaining why a confirmed-unavailable
  subtitle backfill is being skipped.
  """
  def unavailable_skip_detail(%MediaItem{} = media_item, %MediaProfile{} = profile) do
    checked_date =
      case media_item.subtitle_checked_at do
        %DateTime{} = dt -> Calendar.strftime(dt, "%Y-%m-%d")
        _ -> "unknown date"
      end

    sub_kind = if profile.download_auto_subs, do: "manual or auto-generated", else: "manual"
    langs = normalize_sub_langs(profile.sub_langs)

    "No matching #{sub_kind} #{langs} subtitles were found on #{checked_date}. " <>
      "Next automatic recheck after #{recheck_interval_days()} days, or when subtitle preferences change."
  end

  defp normalize_sub_langs(nil), do: ""
  defp normalize_sub_langs(langs) when is_binary(langs), do: String.trim(langs)
end
