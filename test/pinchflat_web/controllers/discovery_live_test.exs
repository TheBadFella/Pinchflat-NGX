defmodule PinchflatWeb.DiscoveryLiveTest do
  use PinchflatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Pinchflat.ProfilesFixtures

  alias Pinchflat.Discovery
  alias Pinchflat.Discovery.Suggestion
  alias Pinchflat.Discovery.Worker
  alias Pinchflat.Settings
  alias PinchflatWeb.DiscoveryLive

  @channel_id "UC" <> String.duplicate("a", 22)
  @second_channel_id "UC" <> String.duplicate("b", 22)

  test "renders Channel Discovery in the app shell", %{conn: conn} do
    html = conn |> get(~p"/discovery") |> html_response(200)

    assert html =~ "Channel Discovery"
    assert html =~ "No channel suggestions yet"
    assert html =~ ~s(id="sidebar-search-button")
    assert html =~ ~s(href="/sources")
    assert html =~ "mx-auto max-w-screen-2xl"
    assert html =~ "data-phx-session"
  end

  test "renders the explicit disabled scheduled state", %{conn: conn} do
    assert {:ok, false} = Settings.set(channel_discovery_enabled: false)

    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    assert has_element?(view, ~s(#discovery-status-panel[data-discovery-enabled="false"]))
    assert has_element?(view, ~s([data-setting="channel_discovery_enabled"]), "Disabled")
  end

  test "refreshes suggestions created after mount", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    assert has_element?(view, "#discovery-empty")

    suggestion = suggestion_fixture()

    view
    |> element("#discovery-refresh")
    |> render_click()

    assert has_element?(view, "#discovery-suggestion-#{suggestion.external_channel_id}")
    assert has_element?(view, "#discovery-suggestion-#{suggestion.external_channel_id} dd", "Fixture evidence")
  end

  test "dismisses and restores a validated suggestion through the live view", %{conn: conn} do
    suggestion = suggestion_fixture()
    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    assert has_element?(view, "#discovery-suggestion-#{suggestion.external_channel_id}")
    assert has_element?(view, "#discovery-suggestion-#{suggestion.external_channel_id} dd", "Fixture evidence")

    view
    |> element("#dismiss-suggestion-#{suggestion.external_channel_id}")
    |> render_click()

    refute has_element?(view, "#discovery-suggestion-#{suggestion.external_channel_id}")
    assert has_element?(view, "#dismissed-#{suggestion.external_channel_id}")

    view
    |> element("#restore-suggestion-#{suggestion.external_channel_id}")
    |> render_click()

    assert has_element?(view, "#discovery-suggestion-#{suggestion.external_channel_id}")
    refute has_element?(view, "#dismissed-#{suggestion.external_channel_id}")
  end

  test "loads another page and keeps blocked channels out of the results", %{conn: conn} do
    suggestions =
      for i <- 1..14 do
        channel_id = "UC" <> String.pad_leading(Integer.to_string(i), 22, "0")
        suggestion_fixture(%{external_channel_id: channel_id, score: 100 - i})
      end

    [first | _tail] = suggestions
    last = List.last(suggestions)
    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})
    assert has_element?(view, ~s([data-suggestion-count="12"]))

    view |> element("#dismiss-suggestion-#{first.external_channel_id}") |> render_click()
    assert has_element?(view, "#discovery-dismissed-heading", "Blocked channels")
    assert has_element?(view, ~s([data-suggestion-count="12"]))
    refute has_element?(view, "#discovery-suggestion-#{first.external_channel_id}")

    view |> element("#discovery-load-more") |> render_click()
    assert has_element?(view, "#discovery-suggestion-#{last.external_channel_id}")
    assert has_element?(view, ~s([data-suggestion-count="13"]))
    view |> element("#discovery-load-more") |> render_click()
    assert has_element?(view, ~s(#discovery-load-more[disabled]))
    assert_enqueued(worker: Pinchflat.Discovery.Worker, args: %{"manual" => true})
    refute has_element?(view, "#discovery-suggestion-#{first.external_channel_id}")
  end

  test "accepting a suggestion redirects to a channel source form", %{conn: conn} do
    original_url = "https://www.youtube.com/channel/#{@channel_id}"
    suggestion = suggestion_fixture(%{canonical_url: original_url})
    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    assert {:error, {:live_redirect, %{to: to}}} =
             view
             |> element("#accept-suggestion-#{suggestion.external_channel_id}")
             |> render_click()

    uri = URI.parse(to)
    assert uri.path == "/sources/new"
    assert %{"original_url" => ^original_url, "source_type" => "channel"} = URI.decode_query(uri.query || "")
  end

  test "accepting keeps the suggestion until the source is saved", %{conn: conn} do
    suggestion = suggestion_fixture()
    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    assert {:error, {:live_redirect, _}} =
             view
             |> element("#accept-suggestion-#{suggestion.external_channel_id}")
             |> render_click()

    assert %Suggestion{state: :validated} = Discovery.get_suggestion!(suggestion.id)
    assert [%Suggestion{id: id}] = Discovery.list_suggestions()
    assert id == suggestion.id

    Pinchflat.SourcesFixtures.source_fixture(collection_type: :channel, collection_id: suggestion.external_channel_id)

    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})
    refute has_element?(view, "#accept-suggestion-#{suggestion.external_channel_id}")
  end

  test "accepting an invalid prefill still uses normal source validation", %{conn: conn} do
    invalid_url = "https://www.youtube.com/watch"
    suggestion = suggestion_fixture(%{canonical_url: invalid_url})
    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    assert {:error, {:live_redirect, %{to: to}}} =
             view
             |> element("#accept-suggestion-#{suggestion.external_channel_id}")
             |> render_click()

    assert html_response(get(conn, to), 200) =~ invalid_url

    response =
      post(conn, ~p"/sources",
        source: %{
          original_url: invalid_url,
          source_type: "channel",
          media_profile_id: media_profile_fixture().id
        }
      )
      |> html_response(200)

    assert response =~ "must be a channel, playlist, or single video URL"
    assert response =~ invalid_url
  end

  test "queues a scan without running external commands", %{conn: conn} do
    deny(YtDlpRunnerMock, :run, 5)

    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    html = view |> element("#discovery-scan") |> render_click()

    assert html =~ ~s(data-status="queued")
    assert html =~ "Scan queued."
    assert [%Oban.Job{state: "available"}] = all_enqueued(worker: Pinchflat.Discovery.Worker)

    html = render_click(view, "scan")
    assert html =~ ~s(data-status="busy")
    assert html =~ "Scan in progress."
  end

  test "updates suggestions and status from a channel discovery completion broadcast", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    suggestion = suggestion_fixture(%{channel_name: "Broadcast fixture"})
    refute has_element?(view, "#discovery-suggestion-#{suggestion.external_channel_id}")

    assert :ok = Discovery.broadcast_completion(%{status: :completed, inserted_count: 1})

    html = render(view)
    assert html =~ ~s(data-status="completed")
    assert html =~ "Scan completed. 1 suggestion is available from this scan."
    assert has_element?(view, "#discovery-suggestion-#{suggestion.external_channel_id}", "Broadcast fixture")
  end

  test "explains empty results when Load more queues a scan that finds no new suggestions", %{conn: conn} do
    first =
      suggestion_fixture(%{
        external_channel_id: @channel_id,
        canonical_url: "https://www.youtube.com/channel/#{@channel_id}",
        channel_name: "Channel One",
        score: 10
      })

    second =
      suggestion_fixture(%{
        external_channel_id: @second_channel_id,
        canonical_url: "https://www.youtube.com/channel/#{@second_channel_id}",
        channel_name: "Channel Two",
        score: 9
      })

    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    view |> element("#discovery-load-more") |> render_click()
    assert has_element?(view, ~s(#discovery-load-more[disabled]))

    assert {:ok, %Suggestion{id: first_id}} =
             Discovery.upsert_suggestion(%{
               external_channel_id: first.external_channel_id,
               canonical_url: first.canonical_url,
               channel_name: "Channel One",
               evidence: "Re-validated evidence",
               score: 10,
               state: :validated
             })

    assert {:ok, %Suggestion{id: second_id}} =
             Discovery.upsert_suggestion(%{
               external_channel_id: second.external_channel_id,
               canonical_url: second.canonical_url,
               channel_name: "Channel Two",
               evidence: "Re-validated evidence",
               score: 9,
               state: :validated
             })

    assert first_id == first.id
    assert second_id == second.id

    assert :ok = Discovery.broadcast_completion(%{status: :completed, inserted_count: 2})

    assert has_element?(
             view,
             "#discovery-status",
             "No new channels found. Discovery reads your sources' descriptions and featured channels, so adding sources gives it more to work with."
           )

    refute has_element?(view, ~s(#discovery-load-more[disabled]))

    assert :ok = Discovery.broadcast_completion(%{status: :completed, inserted_count: 0})
    assert has_element?(view, "#discovery-status", "Scan completed. No eligible new suggestions were found.")
  end

  test "shows the scan count notice when Load more finds a new validated suggestion", %{conn: conn} do
    first =
      suggestion_fixture(%{
        external_channel_id: @channel_id,
        canonical_url: "https://www.youtube.com/channel/#{@channel_id}",
        channel_name: "Channel One",
        score: 10
      })

    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    view |> element("#discovery-load-more") |> render_click()
    assert has_element?(view, ~s(#discovery-load-more[disabled]))

    new_suggestion =
      suggestion_fixture(%{
        external_channel_id: @second_channel_id,
        canonical_url: "https://www.youtube.com/channel/#{@second_channel_id}",
        channel_name: "New Channel",
        score: 9
      })

    assert :ok = Discovery.broadcast_completion(%{status: :completed, inserted_count: 2})

    assert has_element?(view, "#discovery-status", "Scan completed. 2 suggestions are available from this scan.")
    assert has_element?(view, "#discovery-suggestion-#{first.external_channel_id}")
    assert has_element?(view, "#discovery-suggestion-#{new_suggestion.external_channel_id}", "New Channel")

    refute render(view) =~
             "No new channels found. Discovery reads your sources' descriptions and featured channels, so adding sources gives it more to work with."
  end

  test "uses the normal empty scan notice when Scan now finds no new suggestions", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})

    view |> element("#discovery-scan") |> render_click()

    assert :ok = Discovery.broadcast_completion(%{status: :completed, inserted_count: 0})

    assert has_element?(view, "#discovery-status", "Scan completed. No eligible new suggestions were found.")

    refute render(view) =~
             "No new channels found. Discovery reads your sources' descriptions and featured channels, so adding sources gives it more to work with."
  end

  test "Load more follows featured links beyond the saved suggestions and does not immediately revisit them", %{
    conn: conn
  } do
    Settings.set(channel_discovery_featured_enabled: true)

    seed =
      suggestion_fixture(%{
        external_channel_id: @channel_id,
        channel_name: "Woodturning Workshop",
        generators: "related"
      })

    suggestion_fixture(%{
      external_channel_id: @second_channel_id,
      canonical_url: "https://www.youtube.com/channel/#{@second_channel_id}",
      channel_name: "Unrelated channel mentioned in passing",
      generators: "mention"
    })

    new_id = "UC" <> String.duplicate("c", 22)
    blocked_id = "UC" <> String.duplicate("d", 22)

    suggestion_fixture(%{
      external_channel_id: blocked_id,
      canonical_url: "https://www.youtube.com/channel/#{blocked_id}",
      state: :dismissed,
      generators: "featured"
    })

    expect(YtDlpRunnerMock, :run, fn url, :channel_discovery_featured, _opts, _template, _extra ->
      assert url == seed.canonical_url <> "/featured"

      {:ok,
       Jason.encode!(%{
         _type: "playlist",
         id: @channel_id,
         entries: [
           %{id: @second_channel_id, title: "Already saved"},
           %{id: blocked_id, title: "Blocked channel"},
           %{id: new_id, title: "Woodturning Tool School"}
         ]
       })}
    end)

    expect(YtDlpRunnerMock, :run, fn url, :channel_discovery_validate, _opts, _template, _extra ->
      assert url == "https://www.youtube.com/channel/#{new_id}"
      {:ok, Jason.encode!(%{_type: "playlist", id: new_id, title: "Woodturning Tool School"})}
    end)

    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})
    refute render(view) =~ "Woodturning Tool School"

    view |> element("#discovery-load-more") |> render_click()
    assert [%Oban.Job{args: args}] = all_enqueued(worker: Worker)
    assert :ok = perform_job(Worker, args)

    assert %Suggestion{generators: "expanded"} = Discovery.get_suggestion_by_external_channel_id(new_id)
    assert :sys.get_state(view.pid).socket.assigns.scan_status == :completed
    assert has_element?(view, "#discovery-suggestion-#{new_id}", "Woodturning Tool School")
    assert %Suggestion{state: :dismissed} = Discovery.get_suggestion_by_external_channel_id(blocked_id)
    assert {:ok, %{generated_count: 0, checked_count: 0}} = Discovery.scan(manual: true, load_more: true)
  end

  test "Load more finds a new collaborator when the featured shelf contains only the seed", %{conn: conn} do
    Settings.set(channel_discovery_featured_enabled: true)
    Pinchflat.SourcesFixtures.source_fixture(%{collection_name: "Woodturning Basics"})
    seed = suggestion_fixture(%{channel_name: "Woodturning Workshop", generators: "featured"})
    unrelated_id = "UC" <> String.duplicate("e", 22)

    expect(YtDlpRunnerMock, :run, fn url, :channel_discovery_featured, _opts, _template, _extra ->
      assert url == seed.canonical_url <> "/featured"

      {:ok,
       Jason.encode!(%{
         _type: "playlist",
         entries: [%{url: "https://www.youtube.com/@woodturningworkshop/videos", title: "Videos"}]
       })}
    end)

    expect(YtDlpRunnerMock, :run, fn url, :channel_discovery_validate, _opts, _template, _extra ->
      assert url == "https://www.youtube.com/@woodturningworkshop"
      {:ok, Jason.encode!(%{_type: "playlist", id: @channel_id, title: seed.channel_name})}
    end)

    expect(YoutubeBrowserProviderMock, :search_videos, fn query, opts ->
      assert query == ~s("Woodturning Workshop" collaboration)
      assert opts[:limit] == 15

      {:ok,
       [
         %{channel_id: @channel_id, title: "Sharpening tools with Woodturning Workshop"},
         %{channel_id: unrelated_id, title: "A collaboration with Woodturning Workshop Supplies"},
         %{channel_id: unrelated_id, title: "Cooking with friends at Woodturning Workshop"},
         %{channel_id: "UC" <> String.duplicate("f", 22), title: "News with Woodturning Workshop"},
         %{channel_id: unrelated_id, title: "I bought a Woodturning Workshop"},
         %{channel_id: @second_channel_id, title: "Making a Bowl with Woodturning Workshop"}
       ]}
    end)

    expect(YtDlpRunnerMock, :run, 2, fn url, :channel_discovery_validate, _opts, _template, _extra ->
      id = List.last(String.split(url, "/"))
      name = if id == @second_channel_id, do: "Woodturning Tool School", else: "Daily Football News"
      {:ok, Jason.encode!(%{_type: "playlist", id: id, title: name})}
    end)

    {:ok, view, _html} = live_isolated(conn, DiscoveryLive, session: %{})
    view |> element("#discovery-load-more") |> render_click()
    assert [%Oban.Job{args: %{"load_more" => true} = args}] = all_enqueued(worker: Worker)
    assert :ok = Discovery.subscribe()
    assert :ok = perform_job(Worker, args)

    assert_receive %Phoenix.Socket.Broadcast{event: "scan_completed", payload: %{checked_count: 3, inserted_count: 1}}
    assert is_nil(Discovery.get_suggestion_by_external_channel_id("UC" <> String.duplicate("f", 22)))

    assert %Suggestion{generators: "collaboration"} =
             Discovery.get_suggestion_by_external_channel_id(@second_channel_id)

    assert :sys.get_state(view.pid).socket.assigns.scan_status == :completed
    assert has_element?(view, "#discovery-suggestion-#{@second_channel_id}", "Woodturning Tool School")
    assert has_element?(view, "#discovery-suggestions", "Collaboration mentioned in a video title")
    assert is_nil(Discovery.get_suggestion_by_external_channel_id(unrelated_id))
  end

  defp suggestion_fixture(attrs \\ %{}) do
    {:ok, %Suggestion{} = suggestion} =
      Discovery.upsert_suggestion(
        Map.merge(
          %{
            external_channel_id: @channel_id,
            canonical_url: "https://www.youtube.com/channel/#{@channel_id}",
            channel_name: "Fixture channel",
            evidence: "Fixture evidence",
            score: 8
          },
          attrs
        )
      )

    suggestion
  end
end
