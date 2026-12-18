defmodule Pinchflat.SponsorBlock.Remux do
  @moduledoc "Stages updated chapters alongside a local file and verifies its copied streams."

  @probe_args ["-v", "error", "-protocol_whitelist", "file,pipe", "-of", "json"]
  @native_chapter_tag "pinchflat_native_chapters"
  @native_chapter_comment_marker "\n\npinchflat_native_chapters="
  @extensions [".mp4", ".mkv", ".webm"]

  @doc "Reports whether a file's container supports a chapter refresh."
  def supported_path?(path), do: String.downcase(Path.extname(path)) in @extensions

  @doc "Reads a local file's duration in seconds and ordered chapter intervals in milliseconds."
  def inspect_media(path) do
    with {:ok, media} <- probe_media(path) do
      {:ok, Map.take(media, [:duration, :chapters, :native_chapters])}
    end
  end

  defp probe_media(path) do
    with true <- supported_path?(path),
         {:ok, %{type: :regular}} <- File.lstat(path),
         args = @probe_args ++ ["-show_entries", "format=duration:format_tags:chapter:stream_disposition=attached_pic"],
         {:ok, json} <- run("30s", "ffprobe", args ++ [Path.expand(path)]),
         {:ok, %{"format" => %{"duration" => value} = format, "chapters" => chapters, "streams" => streams}} <-
           Jason.decode(json),
         {duration, ""} when duration > 0 <- Float.parse(value),
         {:ok, intervals} <- decode_chapters(chapters) do
      tags = Map.get(format, "tags", %{})
      {comment, comment_chapters} = split_native_chapter_comment(metadata_tag(tags, "comment") || "")
      cover? = Enum.any?(streams, &match?(%{"disposition" => %{"attached_pic" => 1}}, &1))

      {:ok,
       %{
         duration: duration,
         chapters: intervals,
         native_chapters: decode_native_chapters(metadata_tag(tags, @native_chapter_tag)) || comment_chapters,
         cover?: cover?,
         comment: comment
       }}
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
      with {:ok, media} <- probe_media(path),
           {:ok, native_options} <- native_chapter_options(changed, native_chapters, media),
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

  defp metadata_tag(tags, tag) do
    Enum.find_value(tags, fn {key, value} -> if String.downcase(key) == tag, do: value end)
  end

  defp decode_native_chapters(json) when is_binary(json) do
    with {:ok, chapters} when is_list(chapters) <- Jason.decode(json),
         true <- Enum.all?(chapters, &valid_chapter?/1) do
      Enum.map(chapters, &List.to_tuple/1)
    else
      _ -> nil
    end
  end

  defp decode_native_chapters(_), do: nil

  defp split_native_chapter_comment(comment) do
    with {[_ | _] = original, [encoded]} <- comment |> String.split(@native_chapter_comment_marker) |> Enum.split(-1),
         chapters when is_list(chapters) <- decode_native_chapters(encoded) do
      {Enum.join(original, @native_chapter_comment_marker), chapters}
    else
      _ -> {comment, nil}
    end
  end

  defp valid_chapter?([from, to, title]) do
    is_integer(from) and is_integer(to) and from >= 0 and to > from and is_binary(title)
  end

  defp valid_chapter?(_), do: false

  defp native_chapter_options(_path, nil, _media), do: {:ok, []}

  defp native_chapter_options(path, chapters, media) do
    encoded = chapters |> Enum.map(&Tuple.to_list/1) |> Jason.encode!()

    if byte_size(encoded) <= 64_000 do
      {:ok, native_chapter_metadata(String.downcase(Path.extname(path)), encoded, media)}
    else
      {:error, :native_chapters_too_large}
    end
  end

  # FFmpeg writes MP4 cover art in the iTunes metadata atoms it skips in mdta mode.
  # Keep the original comment text when using that metadata format for the baseline.
  defp native_chapter_metadata(".mp4", encoded, %{cover?: true, comment: comment}) do
    ["-metadata", "comment=#{comment}#{@native_chapter_comment_marker}#{encoded}"]
  end

  defp native_chapter_metadata(".mp4", encoded, _media) do
    ["-movflags", "use_metadata_tags", "-metadata", "#{@native_chapter_tag}=#{encoded}"]
  end

  defp native_chapter_metadata(_extension, encoded, _media), do: ["-metadata", "#{@native_chapter_tag}=#{encoded}"]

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
