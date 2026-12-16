defmodule Pinchflat.Discovery.Relevance do
  @moduledoc """
  Checks indirect recommendations against local source text and indexed titles.
  Only the score is persisted. No library terms are sent to the provider.
  """

  import Ecto.Query

  alias Pinchflat.Discovery.Candidate
  alias Pinchflat.Discovery.Scoring
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source

  @common ~w(about also best channel check come contact content daily description every featuring find follow
             from have here http https instagram into join just like links live make more official other over
             please shorts show social some subscribe super support that their these they this through tiktok
             today twitch twitter video videos watch weekly welcome what when where which will with world your youtube)

  @doc """
  Returns scored candidates with direct evidence or a topic match.
  With no usable library terms, retains the generator evidence alone.
  """
  def filter_and_score([]), do: []

  def filter_and_score(candidates) do
    topics = library_topics()

    candidates
    |> Enum.map(&match_topics(&1, topics))
    |> Enum.filter(&(topics == [] or direct?(&1) or &1.topic_matches > 0))
    |> Enum.map(&Candidate.with_score(&1, Scoring.score(&1)))
  end

  defp direct?(candidate), do: Enum.any?(candidate.generators, &(&1 in ~w(featured mention)))

  defp library_topics do
    sources =
      Repo.all(
        from s in Source,
          order_by: [desc: s.id],
          limit: 500,
          select: {s.id, s.collection_name, s.custom_name, fragment("substr(?, 1, 1000)", s.description)}
      )

    titles =
      Repo.all(from m in MediaItem, order_by: [desc: m.id], limit: 1000, select: {m.source_id, m.title})
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    sources
    |> Enum.map(fn {id, name, custom, description} ->
      terms([name, custom, description | Map.get(titles, id, [])])
    end)
    |> Enum.reject(&(MapSet.size(&1) == 0))
  end

  # A shared name word is stronger than boilerplate in a channel description.
  # Description matches must occur together in the same library source.
  defp match_topics(candidate, topics) do
    name = terms([candidate.channel_name])
    description = terms([candidate.description])

    matches =
      Enum.count(topics, fn words ->
        not MapSet.disjoint?(name, words) or MapSet.size(MapSet.intersection(description, words)) >= 2
      end)

    %{candidate | topic_matches: min(matches, 3)}
  end

  defp terms(values) do
    values
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(fn value ->
      value
      |> String.slice(0, 1000)
      |> String.downcase()
      |> String.replace(~r/https?:\/\/\S+|@\S+/u, " ")
      |> String.split(~r/[^\p{L}\p{M}]+/u, trim: true)
    end)
    |> Enum.reject(&(String.length(&1) < 4 or &1 in @common))
    |> MapSet.new()
  end
end
