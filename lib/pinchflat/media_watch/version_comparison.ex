defmodule Pinchflat.MediaWatch.VersionComparison do
  @moduledoc "Reads playback details from an active file and its verified saved original."

  alias Pinchflat.MediaWatch.OriginalArchive

  @entries "format=duration,size:stream=codec_type,codec_name,width,height,avg_frame_rate,bit_rate,color_transfer,channels:stream_disposition=attached_pic"

  @doc """
  Returns display rows for the active file and published original, or
  `{:error, :file_unavailable}` if either file cannot be read safely.
  """
  def compare(item, watch) do
    case compare_with_status(item, watch) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Returns comparison rows plus a classification of how the active file relates
  to the saved original: `:identical_bytes`, `:equivalent_streams`, or `:different`.
  """
  def compare_with_status(item, watch) do
    with {:ok, active} <- probe(item.media_filepath),
         {:ok, original_path} <- OriginalArchive.file(watch, "media", verify_hash: false),
         {:ok, original} <- probe(original_path) do
      {:ok,
       %{
         rows: rows(active, original),
         status: classify(item.media_filepath, original_path, active, original)
       }}
    else
      _ -> {:error, :file_unavailable}
    end
  end

  @doc """
  Classifies two probed media files as `:identical_bytes`, `:equivalent_streams`,
  or `:different`.
  """
  def classify(active_path, original_path, active, original) do
    cond do
      identical_bytes?(active_path, original_path) ->
        :identical_bytes

      equivalent_streams?(active, original) ->
        :equivalent_streams

      true ->
        :different
    end
  end

  defp identical_bytes?(path_a, path_b) when is_binary(path_a) and is_binary(path_b) do
    with {:ok, %{size: size_a}} <- File.stat(path_a),
         {:ok, %{size: size_b}} <- File.stat(path_b),
         true <- size_a == size_b,
         {:ok, digest_a} <- sha256_file(path_a),
         {:ok, digest_b} <- sha256_file(path_b) do
      digest_a == digest_b
    else
      _ -> false
    end
  end

  defp identical_bytes?(_, _), do: false

  defp sha256_file(path) do
    digest =
      path
      |> File.stream!(65_536, [])
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    {:ok, digest}
  rescue
    _ -> {:error, :read_failed}
  end

  defp equivalent_streams?(%{video: active_video} = active, %{video: original_video} = original)
       when map_size(active_video) == 0 and map_size(original_video) == 0 do
    {active_rate, original_rate} = bitrates(:audio, active, original)

    not is_nil(active.audio["codec_name"]) and
      active.audio["codec_name"] == original.audio["codec_name"] and
      active.audio["channels"] == original.audio["channels"] and
      within_duration_tolerance?(active.format["duration"], original.format["duration"]) and
      within_bitrate_tolerance?(active_rate, original_rate)
  end

  defp equivalent_streams?(active, original) do
    {active_rate, original_rate} = bitrates(:video, active, original)

    exact_fields = [
      resolution(active) == resolution(original) and not is_nil(resolution(active)),
      frame_rate(active.video["avg_frame_rate"]) == frame_rate(original.video["avg_frame_rate"]),
      active.video["codec_name"] == original.video["codec_name"] and not is_nil(active.video["codec_name"]),
      dynamic_range(active.video["color_transfer"]) == dynamic_range(original.video["color_transfer"]),
      active.audio["codec_name"] == original.audio["codec_name"],
      active.audio["channels"] == original.audio["channels"]
    ]

    Enum.all?(exact_fields) and
      within_duration_tolerance?(active.format["duration"], original.format["duration"]) and
      within_bitrate_tolerance?(active_rate, original_rate)
  end

  # Ogg, Matroska and WebM often have no stream bit rate. The whole-file average
  # stands in only when neither file has one.
  defp bitrates(kind, active, original) do
    case {Map.fetch!(active, kind)["bit_rate"], Map.fetch!(original, kind)["bit_rate"]} do
      {nil, nil} -> {average_bitrate(active.format), average_bitrate(original.format)}
      rates -> rates
    end
  end

  defp average_bitrate(%{"size" => size, "duration" => duration}) when is_binary(size) and is_binary(duration) do
    with {size, ""} <- Float.parse(size),
         {duration, ""} when duration > 0 <- Float.parse(duration) do
      Float.to_string(size * 8 / duration)
    else
      _ -> nil
    end
  end

  defp average_bitrate(_), do: nil

  defp within_duration_tolerance?(nil, nil), do: true

  defp within_duration_tolerance?(a, b) when is_binary(a) and is_binary(b) do
    with {da, ""} <- Float.parse(a),
         {db, ""} <- Float.parse(b) do
      abs(da - db) <= 1.0
    else
      _ -> false
    end
  end

  defp within_duration_tolerance?(_, _), do: false

  defp within_bitrate_tolerance?(a, b) when is_binary(a) and is_binary(b) do
    with {ba, ""} <- Float.parse(a),
         {bb, ""} <- Float.parse(b),
         max_rate <- max(ba, bb),
         true <- max_rate > 0 do
      abs(ba - bb) / max_rate <= 0.05
    else
      _ -> false
    end
  end

  defp within_bitrate_tolerance?(_, _), do: false

  @doc """
  Reads format and primary video/audio stream metadata from a local media file using `ffprobe`.

  Returns `{:ok, %{format: map(), video: map(), audio: map()}} | {:error, :probe_failed}`.
  """
  def probe(path) when is_binary(path) do
    args = [
      "10s",
      "ffprobe",
      "-v",
      "error",
      "-protocol_whitelist",
      "file,pipe",
      "-show_entries",
      @entries,
      "-of",
      "json",
      Path.expand(path)
    ]

    with {:ok, %{type: :regular}} <- File.lstat(path),
         timeout when is_binary(timeout) <- System.find_executable("timeout"),
         {output, 0} <- System.cmd(timeout, args, stderr_to_stdout: true),
         {:ok, %{"format" => format, "streams" => streams}} <- Jason.decode(output) do
      video = Enum.find(streams, %{}, &(&1["codec_type"] == "video" and &1["disposition"]["attached_pic"] != 1))
      audio = Enum.find(streams, %{}, &(&1["codec_type"] == "audio"))
      {:ok, %{format: format, video: video, audio: audio}}
    else
      _ -> {:error, :probe_failed}
    end
  end

  def probe(_), do: {:error, :probe_failed}

  defp rows(active, original) do
    for {label, field} <- [
          {"Resolution", &resolution/1},
          {"Frame rate", &frame_rate(&1.video["avg_frame_rate"])},
          {"Video codec", & &1.video["codec_name"]},
          {"Video bitrate", &bitrate(&1.video["bit_rate"])},
          {"Dynamic range", &dynamic_range(&1.video["color_transfer"])},
          {"Audio codec", & &1.audio["codec_name"]},
          {"Audio bitrate", &bitrate(&1.audio["bit_rate"])},
          {"Audio channels", & &1.audio["channels"]},
          {"Duration", &duration(&1.format["duration"])},
          {"File size", &file_size(&1.format["size"])}
        ] do
      current = field.(active)
      saved = field.(original)
      changed? = not is_nil(current) and not is_nil(saved) and current != saved
      %{label: label, current: current || "Unknown", saved: saved || "Unknown", changed?: changed?}
    end
  end

  defp resolution(%{video: %{"width" => width, "height" => height}}), do: "#{width} × #{height}"
  defp resolution(_), do: nil

  defp frame_rate(nil), do: nil

  defp frame_rate(value) do
    with [n, d] <- String.split(value, "/", parts: 2),
         {numerator, ""} <- Integer.parse(n),
         {denominator, ""} when denominator > 0 <- Integer.parse(d) do
      "#{Float.round(numerator / denominator, 2)} fps"
    else
      _ -> nil
    end
  end

  defp dynamic_range("smpte2084"), do: "HDR (PQ)"
  defp dynamic_range("arib-std-b67"), do: "HDR (HLG)"
  defp dynamic_range(transfer) when transfer in ["bt709", "smpte170m", "smpte240m", "iec61966-2-1"], do: "SDR"
  defp dynamic_range(_), do: nil

  defp bitrate(value), do: display_number(value, &"#{Float.round(&1 / 1_000, 1)} kbps")
  defp duration(value), do: display_number(value, &"#{Float.round(&1, 2)} s")

  defp file_size(value) do
    display_number(value, fn
      bytes when bytes < 1_048_576 -> "#{Float.round(bytes / 1024, 1)} KiB"
      bytes -> "#{Float.round(bytes / 1_048_576, 2)} MiB"
    end)
  end

  defp display_number(value, format) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} -> format.(number)
      _ -> nil
    end
  end

  defp display_number(_, _format), do: nil
end
