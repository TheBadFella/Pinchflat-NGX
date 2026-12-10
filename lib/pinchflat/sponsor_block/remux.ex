defmodule Pinchflat.SponsorBlock.Remux do
  @moduledoc "Stages updated chapters alongside a local file and verifies its copied streams."

  @probe_args ["-v", "error", "-protocol_whitelist", "file,pipe", "-of", "json"]
  @native_chapter_tag "pinchflat_native_chapters"

  @doc "Reads a local file's duration in seconds and ordered chapter intervals in milliseconds."
  def inspect_media(path) do
    extension = Path.extname(path) |> String.downcase()

    with true <- extension in [".mp4", ".mkv"],
         {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, json} <- run("30s", "ffprobe", @probe_args ++ ["-show_format", "-show_chapters", Path.expand(path)]),
         {:ok, %{"format" => %{"duration" => value} = format, "chapters" => chapters}} <- Jason.decode(json),
         {duration, ""} when duration > 0 <- Float.parse(value),
         {:ok, intervals} <- decode_chapters(chapters) do
      {:ok, %{duration: duration, chapters: intervals, native_chapters: read_native_chapters(format)}}
    else
      _ -> {:error, :unsupported_chapter_layout}
    end
  end

  @doc """
  Writes a sibling file with the requested chapter intervals and verifies that
  the copied audio, video and subtitle streams match. The caller owns the staged
  file after {:ok, path}. This function does not replace the source file.
  """
  def stage(path, chapters, native_chapters \\ nil) do
    path = Path.expand(path)
    extension = Path.extname(path)
    stem = Path.rootname(path) <> ".pinchflat-chapters-" <> Ecto.UUID.generate()
    changed = stem <> extension
    metadata = stem <> ".ffmetadata"

    try do
      with {:ok, native_options} <- native_chapter_options(changed, native_chapters),
           {:ok, _} <- inspect_media(path),
           {:ok, streams} <- stream_hashes(path),
           :ok <- File.write(metadata, encode_chapters(chapters), [:exclusive]),
           {:ok, _} <- remux(path, metadata, changed, native_options),
           {:ok, ^streams} <- stream_hashes(changed),
           {:ok, %{chapters: ^chapters, native_chapters: ^native_chapters}} <- inspect_media(changed) do
        {:ok, changed}
      else
        error ->
          File.rm(changed)
          stage_error(error)
      end
    after
      File.rm(metadata)
    end
  end

  defp stage_error({:error, reason}), do: {:error, reason}
  defp stage_error(_), do: {:error, :staged_media_mismatch}

  defp remux(path, metadata, changed, native_options) do
    # MP4 muxes its chapter track as data. The output gets a fresh track from
    # ffmetadata, while all audio, video, subtitle and attachment streams copy.
    # Skip files containing other data streams rather than silently dropping them.
    with :ok <- verify_data_streams(path) do
      run(
        "15m",
        "ffmpeg",
        [
          "-v",
          "error",
          "-nostdin",
          "-n",
          "-protocol_whitelist",
          "file,pipe",
          "-i",
          path,
          "-f",
          "ffmetadata",
          "-i",
          metadata,
          "-map",
          "0",
          "-map",
          "-0:d?",
          "-map_metadata",
          "0",
          "-map_chapters",
          "1",
          "-c",
          "copy"
        ] ++ native_options ++ [changed]
      )
    end
  end

  defp read_native_chapters(format) do
    tags = Map.get(format, "tags", %{})
    entry = Enum.find(tags, fn {key, _value} -> String.downcase(key) == @native_chapter_tag end)

    with {_, json} <- entry,
         {:ok, chapters} when is_list(chapters) <- Jason.decode(json),
         true <- Enum.all?(chapters, &valid_chapter?/1) do
      Enum.map(chapters, &List.to_tuple/1)
    else
      _ -> nil
    end
  end

  defp valid_chapter?([from, to, title]) do
    is_integer(from) and is_integer(to) and from >= 0 and to > from and is_binary(title)
  end

  defp valid_chapter?(_), do: false

  defp native_chapter_options(_path, nil), do: {:ok, []}

  defp native_chapter_options(path, chapters) do
    encoded = chapters |> Enum.map(&Tuple.to_list/1) |> Jason.encode!()
    flags = if String.downcase(Path.extname(path)) == ".mp4", do: ["-movflags", "use_metadata_tags"], else: []

    if byte_size(encoded) <= 64_000 do
      {:ok, flags ++ ["-metadata", "#{@native_chapter_tag}=#{encoded}"]}
    else
      {:error, :native_chapters_too_large}
    end
  end

  defp verify_data_streams(path) do
    args = @probe_args ++ ["-select_streams", "d", "-show_entries", "stream=codec_tag_string", path]

    with {:ok, json} <- run("30s", "ffprobe", args),
         {:ok, %{"streams" => streams}} <- Jason.decode(json) do
      case {streams, Path.extname(path) |> String.downcase()} do
        {[], _} -> :ok
        {[%{"codec_tag_string" => "text"}], ".mp4"} -> :ok
        _ -> {:error, :unsupported_data_stream}
      end
    end
  end

  defp stream_hashes(path) do
    run("15m", "ffmpeg", [
      "-v",
      "error",
      "-nostdin",
      "-protocol_whitelist",
      "file,pipe",
      "-i",
      path,
      "-map",
      "0:v?",
      "-map",
      "0:a?",
      "-map",
      "0:s?",
      "-c",
      "copy",
      "-f",
      "streamhash",
      "-hash",
      "sha256",
      "-"
    ])
  end

  defp decode_chapters(chapters) do
    Enum.reduce_while(chapters, {:ok, []}, fn chapter, {:ok, acc} ->
      with %{"start_time" => from, "end_time" => to, "tags" => %{"title" => title}} <- chapter,
           {first, ""} <- Float.parse(from),
           {last, ""} <- Float.parse(to),
           true <- first >= 0 and last > first do
        {:cont, {:ok, [{round(first * 1000), round(last * 1000), title} | acc]}}
      else
        _ -> {:halt, {:error, :invalid_local_chapters}}
      end
    end)
    |> case do
      {:ok, intervals} -> {:ok, Enum.reverse(intervals)}
      error -> error
    end
  end

  defp encode_chapters(chapters) do
    [
      ";FFMETADATA1\n"
      | Enum.map(chapters, fn {from, to, title} ->
          escaped = String.replace(title, ["\\", "=", ";", "#", "\n"], &("\\" <> &1))
          "[CHAPTER]\nTIMEBASE=1/1000\nSTART=#{from}\nEND=#{to}\ntitle=#{escaped}\n"
        end)
    ]
  end

  defp run(timeout, command, args) do
    case System.cmd("timeout", ["--kill-after=5s", timeout, command | args], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {_output, _status} -> {:error, :chapter_tool_failed}
    end
  end
end
