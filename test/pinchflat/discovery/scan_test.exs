defmodule Pinchflat.Discovery.ScanTest do
  use Pinchflat.DataCase

  import Pinchflat.SourcesFixtures

  alias Pinchflat.Discovery
  alias Pinchflat.Discovery.Candidate
  alias Pinchflat.Discovery.Normalizer
  alias Pinchflat.Discovery.Suggestion
  alias Pinchflat.Repo
  alias Pinchflat.Settings

  @channel_id "UC" <> String.duplicate("a", 22)
  @existing_id "UC" <> String.duplicate("b", 22)
  @dismissed_id "UC" <> String.duplicate("c", 22)

  test "deduplicates and excludes existing sources and dismissed suggestions" do
    source_fixture(%{
      collection_type: :channel,
      collection_id: @existing_id,
      original_url: "https://www.youtube.com/channel/#{@existing_id}"
    })

    {:ok, dismissed} = Discovery.upsert_suggestion(suggestion_attrs(@dismissed_id))
    {:ok, _dismissed} = Discovery.dismiss_suggestion(dismissed)

    candidates = [
      candidate(@existing_id, :featured),
      candidate(@dismissed_id, :featured),
      candidate(@channel_id, :mention),
      candidate(@channel_id, :featured)
    ]

    assert [%Candidate{external_channel_id: @channel_id, generators: ["featured", "mention"]}] =
             candidates
             |> Candidate.deduplicate()
             |> Discovery.exclude_candidates()
  end

  test "persists a validated suggestion idempotently" do
    assert [%Candidate{generators: ["featured", "mention"]} = candidate] =
             Candidate.deduplicate([candidate(@channel_id, :mention), candidate(@channel_id, :featured)])

    assert {:ok, [first]} = Discovery.persist_suggestions([candidate], now: ~U[2026-09-10 00:00:00Z])
    assert {:ok, [second]} = Discovery.persist_suggestions([candidate], now: ~U[2026-09-10 00:01:00Z])

    assert first.id == second.id
    assert first.generators == "featured,mention"
    assert Repo.get!(Suggestion, first.id).generators == "featured,mention"
    assert Repo.aggregate(Suggestion, :count, :id) == 1
    assert Repo.get!(Suggestion, first.id).state == :validated
  end

  test "does not revalidate a recently validated suggestion" do
    validated_at = ~U[2026-09-10 00:00:00Z]
    candidate = candidate(@channel_id, :mention)
    assert {:ok, [_suggestion]} = Discovery.persist_suggestions([candidate], now: validated_at)

    parent = self()

    assert {:ok, result} =
             Discovery.scan(
               enabled: true,
               mentions_enabled: true,
               featured_enabled: false,
               now: ~U[2026-09-10 01:00:00Z],
               generator_funs: %{mention: fn _opts -> [candidate] end},
               validation_opts: [
                 validate_fun: fn _candidate ->
                   send(parent, :unexpected_validation)
                   {:ok, %{channel_id: @channel_id, channel_name: "Channel"}}
                 end
               ]
             )

    assert result.candidate_count == 0
    assert result.validated_count == 0
    assert result.inserted_count == 0
    refute_received :unexpected_validation
  end

  test "recent suggestions do not fill the validation budget ahead of new candidates" do
    recent = candidate(@channel_id, :mention)
    fresh = candidate(@existing_id, :mention)
    assert {:ok, [_suggestion]} = Discovery.persist_suggestions([recent], now: ~U[2026-09-10 00:00:00Z])

    assert {:ok, %{suggestions: [%Suggestion{external_channel_id: @existing_id}]}} =
             Discovery.scan(
               enabled: true,
               mentions_enabled: true,
               featured_enabled: false,
               max_candidates: 1,
               now: ~U[2026-09-10 01:00:00Z],
               generator_funs: %{mention: fn _opts -> [recent, fresh] end},
               validation_opts: [
                 validate_fun: fn candidate ->
                   {:ok, %{channel_id: candidate.external_channel_id, channel_name: "New channel"}}
                 end
               ]
             )
  end

  test "a failed generator does not erase candidates from another generator" do
    Settings.set(channel_discovery_enabled: false)

    valid_candidate = candidate(@channel_id, :featured)

    assert {:ok, result} =
             Discovery.scan(
               manual: true,
               mentions_enabled: true,
               featured_enabled: true,
               generator_funs: %{
                 mention: fn _opts -> {:error, :generator_failed} end,
                 featured: fn _opts -> [valid_candidate] end
               },
               validation_opts: [
                 max_results: 10,
                 validate_fun: fn _candidate -> {:ok, %{channel_id: @channel_id, channel_name: "Featured"}} end
               ]
             )

    assert result.inserted_count == 1
    assert [%{generator: :mention, reason: :generator_failed}] = result.generator_errors
    assert [%Suggestion{external_channel_id: @channel_id}] = Repo.all(Suggestion)
  end

  test "scan completion excludes a saved channel even when it passed validation" do
    source_fixture(%{collection_type: :channel, collection_id: @existing_id})
    candidate = candidate(@existing_id, :mention)

    assert {:ok, %{validated_count: 1, inserted_count: 0, suggestions: []}} =
             Discovery.scan(
               enabled: true,
               mentions_enabled: true,
               featured_enabled: false,
               existing_sources: [],
               generator_funs: %{mention: fn _opts -> [candidate] end},
               validation_opts: [
                 validate_fun: fn _ -> {:ok, %{channel_id: @existing_id, channel_name: "Saved channel"}} end
               ]
             )
  end

  test "publishes a bounded completion payload" do
    assert :ok = Discovery.subscribe()

    assert {:ok, %{status: :completed}} =
             Discovery.scan(
               enabled: true,
               mentions_enabled: false,
               featured_enabled: false,
               broadcast: true
             )

    assert_receive %Phoenix.Socket.Broadcast{
      topic: "channel_discovery",
      event: "scan_completed",
      payload: %{status: :completed, candidate_count: 0, inserted_count: 0}
    }
  end

  test "suggests channels featured by current suggestions, but only one hop past the user's sources" do
    related_id = "UC" <> String.duplicate("d", 22)
    {:ok, seed} = Discovery.upsert_suggestion(Map.put(suggestion_attrs(@channel_id), :generators, ["mention"]))
    {:ok, _} = Discovery.upsert_suggestion(Map.put(suggestion_attrs(@dismissed_id), :generators, ["related"]))
    parent = self()

    assert {:ok, result} =
             Discovery.scan(
               manual: true,
               mentions_enabled: false,
               featured_enabled: false,
               related_enabled: true,
               generator_opts: [
                 fetch_fun: fn source ->
                   send(parent, {:seed, source.collection_id})
                   [candidate(related_id, :featured)]
                 end
               ],
               validation_opts: [
                 validate_fun: fn _ -> {:ok, %{channel_id: related_id, channel_name: "Related"}} end
               ]
             )

    assert_received {:seed, @channel_id}
    refute_received {:seed, @dismissed_id}
    assert [%Suggestion{external_channel_id: ^related_id, generators: "related"} = found] = result.suggestions
    assert found.evidence == "Featured by a suggested channel"
    assert Repo.get!(Suggestion, seed.id).state == :validated
  end

  test "ranks matches and independent mentions above a single direct mention" do
    source_fixture(%{collection_name: "Pottery", description: "See @artist and @studio and @guest"})
    source_fixture(%{collection_name: "Ceramics", description: "See @guest"})

    identities = %{
      "artist" => {@channel_id, "Pottery Lessons"},
      "studio" => {@existing_id, "Unrelated"},
      "guest" => {@dismissed_id, "Guest"}
    }

    assert {:ok, %{inserted_count: 3}} =
             Discovery.scan(
               manual: true,
               mentions_enabled: true,
               featured_enabled: false,
               validation_opts: [
                 validate_fun: fn candidate ->
                   {id, name} = Map.fetch!(identities, candidate.reference.handle)
                   {:ok, %{channel_id: id, channel_name: name}}
                 end
               ]
             )

    assert [first, second, last] = Discovery.list_suggestions()
    assert first.channel_name == "Guest"
    assert second.channel_name == "Pottery Lessons"
    assert last.channel_name == "Unrelated"
    assert first.score > second.score and second.score > last.score
  end

  test "Load more checks suggested channels against local titles and descriptions" do
    source = source_fixture(%{collection_name: "Making Things", description: "Handmade ceramics"})
    Pinchflat.MediaFixtures.media_item_fixture(%{source_id: source.id, title: "Pottery glazing"})
    {:ok, seed} = Discovery.upsert_suggestion(Map.put(suggestion_attrs(@channel_id), :generators, ["featured"]))

    assert {:ok, result} =
             Discovery.scan(
               manual: true,
               load_more: true,
               featured_enabled: true,
               generator_opts: [
                 fetch_fun: fn _ -> [candidate(@existing_id, :featured), candidate(@dismissed_id, :featured)] end
               ],
               validation_opts: [
                 validate_fun: fn found ->
                   description =
                     if found.external_channel_id == @existing_id, do: "Pottery and ceramics", else: "Sports"

                   {:ok, %{channel_id: found.external_channel_id, channel_name: "Studio", description: description}}
                 end
               ]
             )

    assert [%Suggestion{external_channel_id: @existing_id, generators: "expanded"}] = result.suggestions
    assert is_nil(Discovery.get_suggestion_by_external_channel_id(@dismissed_id))
    assert Repo.get!(Suggestion, seed.id).featured_explored_at
  end

  test "Load more explores the next batch before revisiting the ten highest-scored seeds" do
    channel_ids = for n <- 1..11, do: "UC" <> String.pad_leading(Integer.to_string(n), 22, "0")
    new_id = "UC" <> String.duplicate("e", 22)
    next_id = "UC" <> String.duplicate("f", 22)

    for {id, score} <- Enum.with_index(channel_ids, 1) do
      assert {:ok, %Suggestion{featured_explored_at: nil}} =
               Discovery.upsert_suggestion(Map.merge(suggestion_attrs(id), %{generators: ["featured"], score: score}))
    end

    [last_seed | first_batch] = channel_ids
    parent = self()

    opts = [
      manual: true,
      load_more: true,
      featured_enabled: true,
      generator_opts: [
        fetch_fun: fn source ->
          send(parent, {:visited, source.collection_id})
          [candidate(if(source.collection_id == last_seed, do: next_id, else: new_id), :featured)]
        end
      ],
      validation_opts: [
        validate_fun: fn found -> {:ok, %{channel_id: found.external_channel_id, channel_name: found.channel_name}} end
      ]
    ]

    assert {:ok, %{suggestions: [%Suggestion{external_channel_id: ^new_id}]}} = Discovery.scan(opts)
    for id <- first_batch, do: assert_received({:visited, ^id})
    refute_received {:visited, _}

    assert {:ok, %{suggestions: [%Suggestion{external_channel_id: ^next_id}]}} = Discovery.scan(opts)
    assert_received {:visited, ^last_seed}
    refute_received {:visited, _}
  end

  defp candidate(channel_id, generator) do
    reference = Normalizer.normalize_reference(channel_id)
    Candidate.from_reference(reference, generator, %{channel_name: "Channel #{channel_id}"})
  end

  defp suggestion_attrs(channel_id) do
    %{
      external_channel_id: channel_id,
      canonical_url: "https://www.youtube.com/channel/#{channel_id}",
      channel_name: "Suggestion #{channel_id}",
      evidence: "Mentioned in local metadata",
      score: 8
    }
  end
end
