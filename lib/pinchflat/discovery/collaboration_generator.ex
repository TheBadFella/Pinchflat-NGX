defmodule Pinchflat.Discovery.CollaborationGenerator do
  @moduledoc false

  alias Pinchflat.Discovery.Candidate
  alias Pinchflat.Discovery.Normalizer
  alias Pinchflat.YoutubeBrowser

  @result_limit 15
  @timeout 10_000
  @credit ~S"\b(?:with|ft|feat|featuring|collab(?:oration)?(?:\s+with)?)\.?\s+@?"

  def generate(seeds) do
    provider = YoutubeBrowser.provider()

    {candidates, failed?} =
      Enum.reduce(seeds, {[], false}, fn seed, {candidates, failed?} ->
        case search(seed, provider) do
          {:ok, matches} -> {matches ++ candidates, failed?}
          {:error, _reason} -> {candidates, true}
        end
      end)

    if failed? and candidates == [], do: {:error, :runner_failed}, else: {:ok, candidates}
  end

  defp search(seed, provider) do
    name = seed.channel_name |> String.replace(~r/["\r\n]/, " ") |> String.trim() |> String.slice(0, 100)

    if name == seed.external_channel_id or String.length(name) < 4 do
      {:ok, []}
    else
      credit = Regex.compile!("#{@credit}#{Regex.escape(name)}(?=\\s*(?:$|[\\p{P}+&]|\\band\\b))", "iu")

      with {:ok, videos} <- provider.search_videos(~s("#{name}" collaboration), limit: @result_limit, timeout: @timeout) do
        candidates =
          videos
          |> Enum.take(@result_limit)
          |> Enum.flat_map(fn video ->
            if video.channel_id != seed.external_channel_id and Normalizer.valid_channel_id?(video.channel_id) and
                 Regex.match?(credit, video.title) do
              [Candidate.from_reference(Normalizer.normalize_reference(video.channel_id), :collaboration)]
            else
              []
            end
          end)

        {:ok, candidates}
      end
    end
  end
end
