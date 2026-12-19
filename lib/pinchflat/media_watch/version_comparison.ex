defmodule Pinchflat.MediaWatch.VersionComparison do
  @moduledoc "Reads playback details from an active file and its verified saved original."

  alias Pinchflat.MediaWatch.OriginalArchive

  @entries "format=duration,size:stream=codec_type,codec_name,width,height,avg_frame_rate,bit_rate,color_transfer,channels:stream_disposition=attached_pic"

  @doc """
  Returns display rows for the active file and published original, or
  `{:error, :file_unavailable}` if either file cannot be read safely.
  """
  def compare(item, watch) do
    with {:ok, active} <- probe(item.media_filepath),
         {:ok, original_path} <- OriginalArchive.file(watch, "media", verify_hash: false),
         {:ok, original} <- probe(original_path) do
      {:ok, rows(active, original)}
    else
      _ -> {:error, :file_unavailable}
    end
  end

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
