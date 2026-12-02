defmodule PinchflatWeb.Sources.SourceStatisticsLiveTest do
  use PinchflatWeb.ConnCase

  import Mox
  import Phoenix.LiveViewTest
  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.DeletionHistory
  alias Pinchflat.DeletionHistory.DeletionEvent
  alias Pinchflat.Media
  alias Pinchflat.Repo
  alias Pinchflat.SlowIndexing.MediaCollectionIndexingWorker
  alias Pinchflat.Sources
  alias PinchflatWeb.Sources.SourceStatisticsLive
  alias PinchflatWeb.Telemetry

  test "picks up newly indexed entries before the source is deleted", %{conn: conn} do
    stub(UserScriptRunnerMock, :run, fn _event, _data -> {:ok, "", 0} end)
    profile = media_profile_fixture(%{shorts_behaviour: :exclude})
    source = source_fixture(media_profile_id: profile.id, index_cutoff_date: ~D[2026-11-25])
    kept = media_item_with_attachments(%{source_id: source.id})
    deleted = media_item_with_attachments(%{source_id: source.id})
    media_item_fixture(source_id: source.id, media_filepath: nil, prevent_download: true)

    for _ <- 1..5 do
      media_item_fixture(source_id: source.id, media_filepath: nil, short_form_content: true)
    end

    {:ok, _} = Media.delete_media_files(deleted, %{prevent_download: true})
    statistics = Media.source_media_statistics(source)
    session = %{"source_id" => source.id, "statistics" => statistics}
    {:ok, view, _html} = live_isolated(conn, SourceStatisticsLive, session: session)

    assert has_element?(view, ~s([aria-label="Downloaded: 1"]))
    assert has_element?(view, ~s([aria-label="Prevented: 2"]))
    assert has_element?(view, ~s([aria-label="Unavailable / Skipped: 5"]))

    media_item_fixture(
      source_id: source.id,
      media_filepath: nil,
      short_form_content: true,
      uploaded_at: ~U[2026-11-25 12:00:00Z]
    )

    assert {:ok, task} = MediaCollectionIndexingWorker.kickoff_with_task(source)
    job = Repo.get!(Oban.Job, task.job_id)
    Telemetry.job_state_change_broadcast([:oban, :job, :stop], %{}, %{job: job, state: :success}, [])

    assert :sys.get_state(view.pid).socket.assigns.refresh_pending
    send(view.pid, :refresh_statistics)
    assert has_element?(view, ~s([aria-label="Unavailable / Skipped: 6"]))

    assert {:ok, _} = Sources.delete_source(source, delete_files: true)
    refute File.exists?(kept.media_filepath)

    assert {[%DeletionEvent{kind: :source, item_count: 9, media_files_removed: 1} | _], 1} =
             DeletionHistory.list_page(1, 10)
  end
end
