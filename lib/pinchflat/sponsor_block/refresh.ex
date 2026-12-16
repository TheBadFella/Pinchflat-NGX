defmodule Pinchflat.SponsorBlock.Refresh do
  @moduledoc "Plans and stages a local SponsorBlock chapter refresh."

  alias Pinchflat.Media.MediaItem
  alias Pinchflat.MediaWatch.ReplacementIntent
  alias Pinchflat.Sources.Source
  alias Pinchflat.SponsorBlock.ChapterPlan
  alias Pinchflat.SponsorBlock.Remux
  alias Pinchflat.SponsorBlock.Segments

  @doc "Reports whether the item has a local video configured to mark SponsorBlock chapters."
  def configured?(%MediaItem{media_filepath: path, source: %Source{} = source}) when is_binary(path) do
    String.downcase(Path.extname(path)) in [".mp4", ".mkv"] and
      not Source.other_site?(source) and not Source.archived?(source) and
      Source.effective_sponsorblock_mark_categories(source) != [] and
      Source.effective_sponsorblock_remove_categories(source) == []
  end

  def configured?(_item), do: false

  @doc """
  Stages a refreshed file, returns {:ok, :unchanged}, or explains why a refresh
  cannot safely use this local timeline. The caller must own file publication.
  """
  def stage(%MediaItem{media_filepath: path, source: %Source{} = source} = item) when is_binary(path) do
    categories = Source.effective_sponsorblock_mark_categories(source)

    if configured?(item) do
      stage_item(item, path, categories)
    else
      {:error, :not_sponsorblock_mark_mode}
    end
  end

  def stage(_item), do: {:error, :local_media_missing}

  defp stage_item(item, path, categories) do
    with {:ok, %{duration: duration, chapters: chapters, native_chapters: recorded}} <- Remux.inspect_media(path),
         :ok <- require_indexed_timeline(item.duration_seconds, duration),
         {:ok, native} <- native_chapters(item, recorded, chapters, duration),
         {:ok, marks} <- Segments.fetch(item.media_id, categories, duration) do
      case ChapterPlan.compare(native, chapters, marks, round(duration * 1000), item.title) do
        :unchanged -> {:ok, :unchanged}
        {:replace, updated} -> Remux.stage(path, updated, native)
      end
    end
  end

  defp require_indexed_timeline(indexed, local) when is_integer(indexed) and abs(indexed - local) <= 1, do: :ok
  defp require_indexed_timeline(_indexed, _local), do: {:error, :unverified_sponsorblock_timeline}

  defp native_chapters(_item, recorded, _current, _duration) when is_list(recorded), do: {:ok, recorded}

  defp native_chapters(item, nil, current, duration) do
    if Enum.any?(current, &sponsor_mark?/1) do
      read_native_sidecar(item.metadata_filepath, item.media_id, duration)
    else
      {:ok, current}
    end
  end

  defp read_native_sidecar(path, video_id, duration) when is_binary(path) do
    with :ok <- ReplacementIntent.safe_active_path(path),
         {:ok, %{type: :regular, size: size}} when size <= 5_000_000 <- File.lstat(path),
         {:ok, contents} <- File.read(path),
         {:ok, %{"id" => ^video_id, "duration" => indexed, "chapters" => chapters}} when is_list(chapters) <-
           Jason.decode(contents),
         true <- is_number(indexed) and abs(indexed - duration) <= 1 do
      decode_native_chapters(chapters, round(duration * 1000))
    else
      _ -> {:error, :native_chapters_unavailable}
    end
  end

  defp read_native_sidecar(_path, _video_id, _duration), do: {:error, :native_chapters_unavailable}

  defp decode_native_chapters(chapters, duration) do
    Enum.reduce_while(chapters, {:ok, []}, fn chapter, {:ok, acc} ->
      with %{"start_time" => first, "end_time" => last, "title" => title} <- chapter,
           true <- is_number(first) and is_number(last) and is_binary(title),
           from = round(first * 1000),
           to = min(round(last * 1000), duration),
           true <- from >= 0 and to > from and not sponsor_mark?({from, to, title}),
           false <- Map.has_key?(chapter, "categories"),
           true <- acc == [] or elem(hd(acc), 1) <= from do
        {:cont, {:ok, [{from, to, title} | acc]}}
      else
        _ -> {:halt, {:error, :native_chapters_unavailable}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp sponsor_mark?({_from, _to, title}), do: String.starts_with?(title, "[SponsorBlock]:")
end
