defmodule Pinchflat.YtDlp.TransientMedia do
  @moduledoc """
  Classifies yt-dlp errors for media that is not available yet but may become
  available later, such as upcoming or offline live events.

  These are distinct from permanently unavailable media in
  `Pinchflat.YtDlp.UnavailableMedia` so callers can skip the item for now and
  retry on a later index.
  """

  @error_strings [
    "This live event will begin in a few moments",
    "Offline."
  ]

  @doc """
  The list of yt-dlp error substrings indicating transiently unavailable media.
  """
  def error_strings, do: @error_strings

  @doc """
  Returns true if the given yt-dlp error message indicates a transient live
  event that may become available later.
  """
  def error?(message) do
    String.contains?(to_string(message), @error_strings)
  end

  @doc """
  Returns the first matched transient-media substring, or nil if none match.
  """
  def matched_reason(message) do
    string = to_string(message)

    Enum.find(@error_strings, fn substring -> String.contains?(string, substring) end)
  end

  # YouTube rounds its countdowns. Leave time for the broadcast to start,
  # but recheck distant events daily in case the schedule changes.
  @countdown_units %{"second" => 1, "minute" => 60, "hour" => 3600, "day" => 86_400, "week" => 604_800}
  @countdown ~r/(?:This live event will begin|Premieres) in (\d{1,5}) (second|minute|hour|day|week)s?\.?\s*\z/
  @imminent ~r/(?:(?:This live event will begin|Premieres) in a few moments|Premiere will begin shortly)\.?\s*\z/

  @doc "Seconds until the next lookup for a YouTube countdown, or nil for other errors."
  def upcoming_delay(message) when is_binary(message) do
    case Regex.run(@countdown, message) do
      [_, value, unit] ->
        interval = String.to_integer(value) * Map.fetch!(@countdown_units, unit)
        min(interval + 1800, 86_400)

      nil ->
        if Regex.match?(@imminent, message), do: 1800
    end
  end

  def upcoming_delay(_), do: nil
end
