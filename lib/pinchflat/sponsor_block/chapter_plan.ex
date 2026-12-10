defmodule Pinchflat.SponsorBlock.ChapterPlan do
  @moduledoc "Builds a local chapter timeline from native chapters and refreshed marks."

  @labels %{
    "sponsor" => "Sponsor",
    "intro" => "Intermission or Introduction",
    "outro" => "End Screen or Credits",
    "selfpromo" => "Self Promotion",
    "preview" => "Preview or Recap",
    "filler" => "Filler",
    "interaction" => "Interaction Reminder",
    "music_offtopic" => "Non-Music Section",
    "hook" => "Hook"
  }

  @doc """
  Returns :unchanged or {:replace, chapters}. The caller supplies verified native
  chapters separately from the chapters currently embedded in the file.
  All start and end times are in milliseconds.
  """
  def compare(native, current, [], _duration, _fallback) when native == current, do: :unchanged
  def compare(native, current, [], _duration, _fallback) when native != current, do: {:replace, native}

  def compare(native, current, marks, duration, fallback) do
    boundaries =
      for {from, to, _label} <- native ++ marks, reduce: [0, duration] do
        acc -> [from, to | acc]
      end

    chapters =
      boundaries
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(fn [from, to] ->
        {from, to, chapter_title(native, marks, from, fallback)}
      end)
      |> merge_equal_neighbors()
      |> Enum.map(fn {from, to, {_origin, title}} -> {from, to, title} end)

    if chapters == current, do: :unchanged, else: {:replace, chapters}
  end

  defp chapter_title(native, marks, position, fallback) do
    titles =
      marks
      |> Enum.filter(fn {from, to, _category} -> position >= from and position < to end)
      |> Enum.map(fn {_from, _to, category} -> Map.fetch!(@labels, category) end)
      |> Enum.uniq()
      |> Enum.sort()

    case titles do
      [] ->
        Enum.find_value(native, {:gap, fallback}, fn {from, to, title} ->
          if position >= from and position < to, do: {{:native, from}, title}
        end)

      labels ->
        {:mark, "[SponsorBlock]: " <> Enum.join(labels, ", ")}
    end
  end

  defp merge_equal_neighbors(chapters) do
    chapters
    |> Enum.reduce([], fn
      {from, to, title}, [{start, from, title} | earlier] -> [{start, to, title} | earlier]
      chapter, earlier -> [chapter | earlier]
    end)
    |> Enum.reverse()
  end
end
