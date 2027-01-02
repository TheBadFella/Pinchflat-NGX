defmodule Pinchflat.Downloading.QualityComparison do
  @moduledoc """
  Ranks one probed media file against another. Pure: probes (as returned by
  `VersionComparison.probe/1`) and profile preferences in, a result out.
  """

  alias Pinchflat.Settings.CodecPreferences

  @bitrate_tolerance 0.05
  @hdr_transfers ["smpte2084", "arib-std-b67"]

  @type result :: :upgrade | :same | :downgrade | :different_media | :unknown

  @doc """
  Compares `candidate` to `current`. The first criterion that differs decides:
  media kind, lost audio track, height, frame rate, HDR, configured codec
  preference, then bitrate for the same codec and length.

  Options are `:video_preferences` and `:audio_preferences` (parsed codec
  lists) and `:prefer_hdr`.

  Returns :upgrade | :same | :downgrade | :different_media | :unknown
  """
  @spec compare(map(), map(), keyword()) :: result()
  def compare(candidate, current, opts \\ []) do
    case {kind(candidate), kind(current)} do
      {nil, _} -> :unknown
      {_, nil} -> :unknown
      {kind, kind} -> compare_same_kind(kind, candidate, current, opts)
      _ -> :different_media
    end
  end

  @doc """
  Ranks two codec names against an ordered preference list. An unlisted codec
  ranks after every listed one.

  Returns :better | :worse | :unchanged
  """
  def compare_codec(_kind, _current, _candidate, []), do: :unchanged
  def compare_codec(_kind, nil, _candidate, _preferences), do: :unchanged
  def compare_codec(_kind, _current, nil, _preferences), do: :worse

  def compare_codec(kind, current, candidate, preferences) do
    families = Enum.map(preferences, &CodecPreferences.family(kind, &1))
    rank = fn codec -> Enum.find_index(families, &(&1 == CodecPreferences.family(kind, codec))) || length(families) end

    order(rank.(current), rank.(candidate), :better_when_lower)
  end

  defp kind(%{video: video}) when map_size(video) > 0, do: :video
  defp kind(%{audio: audio}) when map_size(audio) > 0, do: :audio
  defp kind(_), do: nil

  defp compare_same_kind(:video, candidate, current, opts) do
    case {height(candidate), height(current)} do
      {new, old} when is_integer(new) and is_integer(old) ->
        first_difference([
          fn -> lost_audio(candidate, current) end,
          fn -> order(new, old) end,
          fn -> frame_rate_order(candidate, current) end,
          fn -> hdr_order(candidate, current, opts[:prefer_hdr]) end,
          fn -> codec_order(candidate, current, opts) end,
          fn -> bitrate_order(:video, candidate, current) end
        ])

      _ ->
        :unknown
    end
  end

  defp compare_same_kind(:audio, candidate, current, opts) do
    first_difference([
      fn -> codec_order(candidate, current, opts) end,
      fn -> bitrate_order(:audio, candidate, current) end
    ])
  end

  defp first_difference(checks) do
    Enum.find_value(checks, :same, fn check ->
      case check.() do
        :same -> nil
        result -> result
      end
    end)
  end

  defp order(new, old) when new > old, do: :upgrade
  defp order(new, old) when new < old, do: :downgrade
  defp order(_, _), do: :same

  defp order(old_rank, new_rank, :better_when_lower) do
    cond do
      new_rank < old_rank -> :better
      new_rank > old_rank -> :worse
      true -> :unchanged
    end
  end

  defp lost_audio(%{audio: new}, %{audio: old}) when map_size(new) == 0 and map_size(old) > 0, do: :downgrade
  defp lost_audio(_, _), do: :same

  # The short side, so that portrait and landscape files use the same measure.
  defp height(%{video: %{"width" => width, "height" => height}}) when is_integer(width) and is_integer(height),
    do: min(width, height)

  defp height(_), do: nil

  # Differences under 1 fps are rounding (29.97 against 30).
  defp frame_rate_order(candidate, current) do
    new = frame_rate(candidate.video["avg_frame_rate"])
    old = frame_rate(current.video["avg_frame_rate"])

    if new && old && abs(new - old) >= 1, do: order(new, old), else: :same
  end

  defp frame_rate(value) when is_binary(value) do
    with [numerator, denominator] <- String.split(value, "/"),
         {numerator, ""} when numerator > 0 <- Integer.parse(numerator),
         {denominator, ""} when denominator > 0 <- Integer.parse(denominator) do
      numerator / denominator
    else
      _ -> nil
    end
  end

  defp frame_rate(_), do: nil

  defp hdr_order(candidate, current, true) do
    order(hdr_rank(candidate), hdr_rank(current))
  end

  defp hdr_order(_, _, _), do: :same

  defp hdr_rank(%{video: video}), do: if(video["color_transfer"] in @hdr_transfers, do: 1, else: 0)

  defp codec_order(candidate, current, opts) do
    results =
      for {kind, preferences} <- [video: opts[:video_preferences], audio: opts[:audio_preferences]] do
        compare_codec(kind, codec(current, kind), codec(candidate, kind), preferences || [])
      end

    cond do
      :worse in results -> :downgrade
      :better in results -> :upgrade
      true -> :same
    end
  end

  defp codec(probe, kind), do: Map.fetch!(probe, kind)["codec_name"]

  defp bitrate_order(kind, candidate, current) do
    with true <- same_length?(candidate, current),
         codec when is_binary(codec) <- codec(candidate, kind),
         ^codec <- codec(current, kind),
         {new, old} when is_number(new) and is_number(old) <- bitrates(kind, candidate, current),
         true <- abs(new - old) / max(new, old) > @bitrate_tolerance do
      order(new, old)
    else
      _ -> :same
    end
  end

  # Cutting segments (SponsorBlock) changes the average bit rate, so it only
  # says something about quality when both files run for the same time.
  defp same_length?(candidate, current) do
    new = number(candidate.format["duration"])
    old = number(current.format["duration"])

    is_number(new) and is_number(old) and abs(new - old) <= 1.0
  end

  # Matroska often has no stream bit rate. The whole-file average stands in only
  # when neither file has one, so the two values always measure the same thing.
  defp bitrates(kind, candidate, current) do
    new = number(Map.fetch!(candidate, kind)["bit_rate"])
    old = number(Map.fetch!(current, kind)["bit_rate"])

    if is_nil(new) and is_nil(old),
      do: {format_bitrate(candidate.format), format_bitrate(current.format)},
      else: {new, old}
  end

  defp format_bitrate(format) do
    size = number(format["size"])
    duration = number(format["duration"])

    if size && duration, do: size * 8 / duration
  end

  defp number(value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} when number > 0 -> number
      _ -> nil
    end
  end

  defp number(_), do: nil
end
