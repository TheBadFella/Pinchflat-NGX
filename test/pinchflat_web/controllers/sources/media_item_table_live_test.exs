defmodule PinchflatWeb.Sources.MediaItemTableLiveTest do
  use PinchflatWeb.ConnCase

  import Ecto.Query, warn: false
  import Phoenix.LiveViewTest
  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.TasksFixtures

  alias PinchflatWeb.Sources.MediaItemTableLive
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.MediaWatch
  alias Pinchflat.MediaWatch.MediaWatch, as: Watch
  alias Pinchflat.MediaWatch.Observation
  alias Pinchflat.Repo
  alias Pinchflat.Tasks

  setup do
    source = source_fixture()

    {:ok, source: source}
  end

  test "shows downloaded and offered formats in the Downloads tab", %{conn: conn} do
    source = source_fixture()

    media_item_fixture(
      source_id: source.id,
      video_height: 1080,
      video_codec: "avc1.640028",
      audio_codec: "mp4a.40.2",
      max_available_height: 2160,
      available_video_codecs: "av01,avc1"
    )

    {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

    assert html =~ "Downloaded as 1080p, avc1 video, mp4a audio"
    assert html =~ "YouTube offered up to 2160p, video codecs av01, avc1"
  end

  describe "job state refreshes" do
    test "a burst of job changes refreshes at once and then once more", %{conn: conn, source: source} do
      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      media_item_fixture(source_id: source.id, title: "First arrival")
      PinchflatWeb.Endpoint.broadcast("job:state", "change", nil)
      assert render(view) =~ "First arrival"

      # Inside the throttle window further job changes must wait for the trailing refresh
      media_item_fixture(source_id: source.id, title: "Second arrival")
      Enum.each(1..5, fn _ -> PinchflatWeb.Endpoint.broadcast("job:state", "change", nil) end)
      refute render(view) =~ "Second arrival"

      send(view.pid, :throttled_refresh)
      assert render(view) =~ "Second arrival"
    end

    test "a reload reaches tables of the same source only", %{conn: conn, source: source} do
      other_source = source_fixture()
      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      media_item_fixture(source_id: source.id, title: "Reloaded item")
      PinchflatWeb.Endpoint.broadcast("media_table:#{other_source.id}", "reload", nil)
      refute render(view) =~ "Reloaded item"

      PinchflatWeb.Endpoint.broadcast("media_table:#{source.id}", "reload", nil)
      assert render(view) =~ "Reloaded item"
    end
  end

  describe "initial rendering" do
    test "cutoff download confirmations respect persisted protection", %{conn: conn} do
      source = source_fixture(download_cutoff_date: ~D[2026-10-17])

      item = media_item_fixture(source_id: source.id, uploaded_at: ~U[2026-10-15 12:00:00Z], media_filepath: nil)
      {:ok, view, _} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "other"))
      assert has_element?(view, "[phx-click=force_download][data-confirm*='published on 2026-10-15']")
      GenServer.stop(view.pid)

      {:ok, _} = Pinchflat.Media.update_media_item(item, %{prevent_culling: true})
      {:ok, protected_view, _} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "other"))
      assert has_element?(protected_view, "[phx-click=force_download]")
      refute has_element?(protected_view, "[phx-click=force_download][data-confirm*='published on 2026-10-15']")
    end

    test "shows message when no records", %{conn: conn, source: source} do
      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source))

      assert html =~ "Nothing Here!"
      refute html =~ "Showing"
    end

    test "an empty search explains the result and can be cleared", %{conn: conn, source: source} do
      item = downloaded_item(source, "SEARCHABLE_WATCH_ITEM")
      {:ok, view, _} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      render_change(view, "search_term", %{"q" => "no-such-title"})
      assert has_element?(view, "p", "No media matches your search.")
      refute has_element?(view, "a", item.title)

      render_change(view, "search_term", %{"q" => ""})
      assert has_element?(view, "a", item.title)
      refute has_element?(view, "p", "No media matches your search.")
    end

    test "shows records when present", %{conn: conn, source: source} do
      media_item = media_item_fixture(source_id: source.id, media_filepath: nil, availability: :subscriber_only)

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source))

      assert html =~ "Showing"
      assert html =~ "Title"
      assert html =~ "Availability"
      assert html =~ "Members-only"
      assert html =~ media_item.title
    end

    test "groups records by newest upload year and exposes accessible collapse state", %{conn: conn, source: source} do
      newest =
        media_item_fixture(
          source_id: source.id,
          title: "NEWEST_YEAR_ITEM",
          uploaded_at: ~U[2025-06-01 12:00:00Z]
        )

      older =
        media_item_fixture(
          source_id: source.id,
          title: "OLDER_YEAR_ITEM",
          uploaded_at: ~U[2024-06-01 12:00:00Z]
        )

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      newest_id = ~s(id="media-year-downloaded-2025")
      older_id = ~s(id="media-year-downloaded-2024")

      assert html =~ newest.title
      assert html =~ older.title
      assert html =~ ~s(aria-label="Toggle 2025 media")
      assert html =~ ~s(aria-label="Toggle 2024 media")
      assert html =~ ~s(aria-expanded="true")
      assert html =~ ~s(aria-expanded="false")
      assert html =~ ~s(aria-controls="media-year-downloaded-2025")
      assert html =~ ~s(x-show="open")

      assert elem(:binary.match(html, newest_id), 0) < elem(:binary.match(html, older_id), 0)
    end
  end

  describe "media_state" do
    test "shows pending media when pending", %{conn: conn, source: source} do
      downloaded_media_item = media_item_fixture(source_id: source.id)
      pending_media_item = media_item_fixture(source_id: source.id, media_filepath: nil)

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "pending"))

      assert html =~ pending_media_item.title
      refute html =~ downloaded_media_item.title
    end

    test "shows downloaded media when downloaded", %{conn: conn, source: source} do
      downloaded_media_item = media_item_fixture(source_id: source.id)
      pending_media_item = media_item_fixture(source_id: source.id, media_filepath: nil)

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      assert html =~ downloaded_media_item.title
      refute html =~ pending_media_item.title
    end

    test "filters downloaded media by watch state and keeps check failures distinct", %{
      conn: conn,
      source: source
    } do
      changed = downloaded_item(source, "CHANGED_WATCH_ITEM")
      unlisted = downloaded_item(source, "UNLISTED_WATCH_ITEM")
      unchanged = downloaded_item(source, "UNCHANGED_WATCH_ITEM")
      check_failed = downloaded_item(source, "CHECK_FAILED_WATCH_ITEM")

      watch_for(changed, %{confirmed_state: "confirmed", current_visibility: "public"})
      watch_for(unlisted, %{current_visibility: "unlisted"})
      watch_for(unchanged, %{current_visibility: "public"})
      watch_for(check_failed, %{last_error_at: now()})

      {:ok, view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      assert html =~ changed.title
      assert html =~ unchanged.title
      assert html =~ "Changed or unavailable"

      render_change(view, "filter_watch_state", %{"watch_filter" => "changed_or_unavailable"})
      html = render(view)

      assert html =~ changed.title
      assert html =~ unlisted.title
      refute html =~ unchanged.title
      refute html =~ check_failed.title

      render_change(view, "filter_watch_state", %{"watch_filter" => "check_failed"})
      html = render(view)

      assert html =~ check_failed.title
      refute html =~ changed.title

      render_change(view, "filter_watch_state", %{"watch_filter" => "all"})
      html = render(view)

      assert html =~ unchanged.title
    end

    test "inconclusive filter includes incomplete and failed remote observations", %{conn: conn, source: source} do
      private_item = downloaded_item(source, "INCOMPLETE_CHECK_ITEM")
      failed_item = downloaded_item(source, "FAILED_CHECK_ITEM")
      verified_item = downloaded_item(source, "VERIFIED_CHECK_ITEM")
      private_watch = watch_for(private_item, %{baseline_visibility: "public", current_visibility: "public"})
      failed_watch = watch_for(failed_item, %{baseline_visibility: "public", current_visibility: "public"})
      watch_for(verified_item, %{baseline_visibility: "public", current_visibility: "public"})
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      assert {:ok, _} =
               MediaWatch.record_observation(private_watch, %Observation{
                 backend: :test,
                 observed_at: now,
                 availability: :private,
                 duration_seconds: nil,
                 livestream: false
               })

      assert {:ok, _} = MediaWatch.record_observation(failed_watch, Observation.unknown(:yt_dlp, :timeout, now))
      {:ok, view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))
      assert html =~ "Inconclusive remote check"
      render_change(view, "filter_watch_state", %{"watch_filter" => "check_failed"})
      html = render(view)
      assert html =~ private_item.title
      assert html =~ failed_item.title
      refute html =~ verified_item.title
    end

    test "shows records that aren't pending or downloaded when other", %{conn: conn} do
      media_profile = media_profile_fixture(shorts_behaviour: :exclude)
      source = source_fixture(media_profile_id: media_profile.id)

      downloaded_media_item = media_item_fixture(source_id: source.id)
      pending_media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      other_media_item = media_item_fixture(source_id: source.id, media_filepath: nil, short_form_content: true)

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "other"))

      assert html =~ other_media_item.title
      refute html =~ downloaded_media_item.title
      refute html =~ pending_media_item.title
    end

    test "shows 'Ignored' status for manually prevented media when other", %{conn: conn, source: source} do
      _media_item = media_item_fixture(source_id: source.id, prevent_download: true, media_filepath: nil)

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "other"))

      assert html =~ "Status"
      assert html =~ "Ignored"
      refute html =~ "Removed"
    end

    test "shows 'Removed' status for culled media even when prevent_download is set", %{conn: conn, source: source} do
      _media_item =
        media_item_fixture(
          source_id: source.id,
          media_filepath: nil,
          prevent_download: true,
          culled_at: DateTime.utc_now()
        )

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "other"))

      assert html =~ "Removed"
      refute html =~ "Ignored"
    end

    test "shows 'Unavailable' status for unavailable media when other", %{conn: conn, source: source} do
      _media_item =
        media_item_fixture(
          source_id: source.id,
          media_filepath: nil,
          prevent_download: true,
          unavailable_at: DateTime.utc_now(),
          unavailable_reason: "members-only content"
        )

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "other"))

      assert html =~ "Unavailable"
      refute html =~ "Ignored"
      refute html =~ "Removed"
    end

    test "shows a forced download while it runs and restores the policy status when it stops", %{
      conn: conn,
      source: source
    } do
      item =
        media_item_fixture(
          source_id: source.id,
          media_filepath: nil,
          prevent_download: true,
          download_prevented_reason: :policy
        )

      {:ok, view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "other"))
      assert html =~ "Blocked by policy"

      view
      |> element(~s(table [phx-click="force_download"][phx-value-media-id="#{item.id}"]))
      |> render_click()

      job = Repo.one!(from(j in Oban.Job, where: j.worker == "Pinchflat.Downloading.MediaDownloadWorker"))
      assert job.args["force"] == true
      refute render(view) =~ "Downloading (forced)"
      Repo.update!(Ecto.Changeset.change(job, state: "executing"))

      reload = %{topic: MediaItemTableLive.reload_topic(source.id), event: "reload"}
      send(view.pid, reload)
      html = render(view)
      assert html =~ "Downloading (forced)"
      refute html =~ "Blocked by policy"

      Repo.update!(Ecto.Changeset.change(job, state: "cancelled"))
      send(view.pid, reload)
      html = render(view)
      assert html =~ "Blocked by policy"
      refute html =~ "Downloading (forced)"
    end

    test "explains a shared download destination conflict", %{conn: conn, source: source} do
      media_item_fixture(
        source_id: source.id,
        media_filepath: nil,
        prevent_download: true,
        download_prevented_reason: :policy,
        last_error:
          "Another library record uses a destination for this download. Set a different output path before retrying."
      )

      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "other"))

      assert has_element?(view, ".download-failure-toggle", "Download path is already in use")
      assert has_element?(view, ".download-failure > p", "Choose a different output path")
      refute render(view) =~ "The cause was not recognized"
    end

    test "shows phase text for active downloads before total size is known", %{conn: conn, source: source} do
      media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)

      {:ok, _task} =
        Tasks.update_task_progress(task, %{
          progress_percent: 0.0,
          progress_status: "Waiting for transfer to start"
        })

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "pending"))

      assert html =~ "Waiting for transfer to start"
    end

    test "shows active download speed in the media table", %{conn: conn, source: source} do
      media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)

      {:ok, _task} =
        Tasks.update_task_progress(task, %{
          progress_percent: 50.0,
          progress_status: "Downloading",
          progress_downloaded_bytes: 512,
          progress_total_bytes: 1024,
          progress_speed_bytes_per_second: 256
        })

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "pending"))

      assert html =~ "512.0 B / 1.0 KiB (512.0 B left) at 256.0 B/s"
    end

    test "shows wrapped full errors inline", %{conn: conn, source: source} do
      media_item =
        media_item_fixture(
          source_id: source.id,
          media_filepath: nil,
          last_error: "ERROR: unable to download video data: HTTP Error 429: Too Many Requests"
        )

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "pending"))

      assert html =~ media_item.title
      assert html =~ "HTTP Error 429"
    end

    test "filters failed media by type and labels retry actions", %{conn: conn, source: source} do
      transient =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          last_error: "Network is unreachable",
          error_type: :transient,
          title: "ALPHA_TRANSIENT_ITEM"
        })

      permanent =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          prevent_download: true,
          download_prevented_reason: :error,
          last_error: "Video unavailable",
          error_type: :permanent,
          title: "OMEGA_PERMANENT_ITEM"
        })

      {:ok, view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "failed"))

      assert html =~ transient.title
      assert html =~ permanent.title
      assert html =~ "Retry Now"
      assert html =~ "Force Retry"

      render_change(view, "filter_error_type", %{"error_type" => "transient"})
      html = render(view)

      assert html =~ transient.title
      refute html =~ permanent.title
      assert html =~ "Transient failure"
    end

    test "sorts pending downloads by state and then task inserted_at", %{conn: conn, source: source} do
      # Setup multiple downloads
      older_item = media_item_fixture(source_id: source.id, media_filepath: nil, uploaded_at: now_minus(2, :days))
      newer_item = media_item_fixture(source_id: source.id, media_filepath: nil, uploaded_at: now_minus(1, :days))

      older_executing_item =
        media_item_fixture(source_id: source.id, media_filepath: nil, uploaded_at: now_minus(3, :days))

      # Enqueue newer first, then older
      {:ok, _task} = MediaDownloadWorker.kickoff_with_task(newer_item)
      {:ok, _task} = MediaDownloadWorker.kickoff_with_task(older_item)

      {:ok, task} = MediaDownloadWorker.kickoff_with_task(older_executing_item)

      Oban.Job
      |> where([j], j.id == ^task.job_id)
      |> Repo.update_all(set: [state: "executing"])

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "pending"))

      assert html =~ older_executing_item.title
    end

    test "shows 'Filtered Out' status for media excluded by profile rules when other", %{conn: conn} do
      media_profile = media_profile_fixture(shorts_behaviour: :exclude)
      source = source_fixture(media_profile_id: media_profile.id)
      _media_item = media_item_fixture(source_id: source.id, media_filepath: nil, short_form_content: true)

      {:ok, _view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "other"))

      assert html =~ "Filtered Out"
    end

    test "keeps existing tabs in list mode even when sent a grid event", %{conn: conn, source: source} do
      media_item_fixture(source_id: source.id, media_filepath: nil)
      media_item_fixture(source_id: source.id, media_filepath: nil, last_error: "Download failed")
      media_item_fixture(source_id: source.id, media_filepath: nil, prevent_download: true)

      for state <- ["pending", "failed", "other"] do
        {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, state))
        refute has_element?(view, "[aria-label='Media layout']")
        render_click(view, "view_change", %{"view" => "grid"})
        refute render(view) =~ "grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3"
        GenServer.stop(view.pid)
      end
    end

    test "toggles between list and grid views", %{conn: conn, source: source} do
      item = media_item_fixture(source_id: source.id, title: "GRID_ITEM", media_filepath: "/downloads/file.mp4")
      {:ok, view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      assert html =~ "Media layout"
      assert has_element?(view, "[aria-label='Media layout']")
      assert has_element?(view, "button[data-view-toggle='list'][aria-pressed='true']")
      assert has_element?(view, "button[data-view-toggle='grid'][aria-pressed='false']")

      # Switch to grid view
      html = render_click(view, "view_change", %{"view" => "grid"})
      assert has_element?(view, "button[data-view-toggle='list'][aria-pressed='false']")
      assert has_element?(view, "button[data-view-toggle='grid'][aria-pressed='true']")
      assert html =~ "grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3"
      assert html =~ item.title

      # Switch back to list view
      html = render_click(view, "view_change", %{"view" => "list"})
      assert has_element?(view, "button[data-view-toggle='list'][aria-pressed='true']")
      assert has_element?(view, "button[data-view-toggle='grid'][aria-pressed='false']")
      assert html =~ "space-y-4 md:hidden"
    end

    test "keeps the layout switch on the count's row, which drops the word Showing on phones", %{
      conn: conn,
      source: source
    } do
      media_item_fixture(source_id: source.id, media_filepath: "/downloads/file.mp4")
      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      assert has_element?(view, "header > [aria-label='Media layout']")
      assert has_element?(view, "header > span.mr-auto span.max-sm\\:sr-only", "Showing")
    end

    test "filters failures by type and shows retry controls only when failures exist", %{conn: conn, source: source} do
      transient =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          last_error: "Temporary network timeout",
          error_type: :transient,
          title: "SOURCE_TRANSIENT_ITEM"
        })

      permanent =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          prevent_download: true,
          download_prevented_reason: :error,
          last_error: "Video removed by uploader",
          error_type: :permanent,
          title: "SOURCE_PERMANENT_ITEM"
        })

      {:ok, view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "failed"))

      assert html =~ transient.title
      assert html =~ permanent.title
      assert html =~ "Retry Transient Failed"
      assert html =~ "Force Retry Permanent"

      # Filter to permanent
      render_change(view, "filter_error_type", %{"error_type" => "permanent"})
      html = render(view)
      assert html =~ permanent.title
      refute html =~ transient.title

      # Filter to transient
      render_change(view, "filter_error_type", %{"error_type" => "transient"})
      html = render(view)
      assert html =~ transient.title
      refute html =~ permanent.title

      # Filter back to all
      render_change(view, "filter_error_type", %{"error_type" => "all"})
      html = render(view)
      assert html =~ transient.title
      assert html =~ permanent.title
    end

    test "retains error filter when a filter slice has zero records", %{conn: conn, source: source} do
      _transient =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          last_error: "Temporary network timeout",
          error_type: :transient,
          title: "ONLY_TRANSIENT_ITEM"
        })

      {:ok, view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "failed"))
      assert html =~ "Retry Transient Failed"
      refute html =~ "Force Retry Permanent"

      # Filter to permanent (0 records)
      render_change(view, "filter_error_type", %{"error_type" => "permanent"})
      html = render(view)
      refute html =~ "Nothing Here!"
      assert html =~ "No media matches your search. Try another search or change the filter."
      assert has_element?(view, "#source-error-type-filter")

      # Switch back to all
      render_change(view, "filter_error_type", %{"error_type" => "all"})
      html = render(view)
      assert html =~ "ONLY_TRANSIENT_ITEM"
    end
  end

  describe "thumbnails" do
    test "renders stored thumbnails in the Videos list and grid views", %{conn: conn, source: source} do
      item =
        media_item_fixture(
          source_id: source.id,
          media_filepath: "/downloads/file.mp4",
          thumbnail_filepath: "/downloads/thumb.jpg"
        )

      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      assert render_element(view, "tbody") =~ ~s(src="/media/#{item.uuid}/episode_image")
      assert render_element(view, "tbody") =~ ~s(loading="lazy")

      render_click(view, "view_change", %{"view" => "grid"})
      assert render_element(view, "article") =~ ~s(src="/media/#{item.uuid}/episode_image")
    end

    test "renders a placeholder when an item has no thumbnail", %{conn: conn, source: source} do
      item =
        media_item_fixture(
          source_id: source.id,
          media_filepath: "/downloads/file.mp4",
          thumbnail_filepath: nil
        )

      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      assert render_element(view, "tbody") =~ ~s(data-icon="hero-film")
      refute render_element(view, "tbody") =~ ~s(/media/#{item.uuid}/episode_image)
    end

    test "P6a: action column header appears only when running tasks exist", %{conn: conn, source: source} do
      item = media_item_fixture(source_id: source.id, media_filepath: nil)

      {:ok, view, html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "pending"))
      refute has_element?(view, "th", "Action")
      refute html =~ ~s(data-icon="hero-stop-solid")

      {:ok, job} = Oban.insert(MediaDownloadWorker.new(%{"id" => item.id}))

      task_fixture(%{media_item_id: item.id, source_id: source.id, job_id: job.id})

      {:ok, view_with_task, html_with_task} =
        live_isolated(conn, MediaItemTableLive, session: create_session(source, "pending"))

      assert has_element?(view_with_task, "th", "Action")
      assert html_with_task =~ ~s(data-icon="hero-stop-solid")
    end
  end

  defp render_element(view, selector) do
    view
    |> element(selector)
    |> render()
  end

  defp downloaded_item(source, title) do
    media_item_fixture(%{source_id: source.id, title: title, media_filepath: "/media/#{title}.mp4"})
  end

  defp watch_for(item, attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    base = %{
      media_item_id: item.id,
      media_item_uuid: item.uuid,
      media_id: item.media_id,
      source_id: item.source_id,
      started_at: now,
      ends_at: DateTime.add(now, 86_400, :second)
    }

    Repo.insert!(%Watch{} |> Watch.changeset(Map.merge(base, attrs)))
  end

  describe "deleting downloaded media" do
    setup do
      stub(UserScriptRunnerMock, :run, fn _event_type, _data -> {:ok, "", 0} end)
      media_item = media_item_with_attachments()

      {:ok, media_item: media_item, source: Repo.get!(Pinchflat.Sources.Source, media_item.source_id)}
    end

    test "list rows and grid cards offer edit and delete", %{conn: conn, source: source, media_item: media_item} do
      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))
      delete_button = "button[aria-label='Delete #{media_item.title}']"

      assert has_element?(view, "table #{delete_button}")
      assert has_element?(view, "article #{delete_button}")

      view |> element("button[data-view-toggle=grid]") |> render_click()

      assert has_element?(view, "article .absolute.right-2.top-2 a[aria-label='Edit #{media_item.title}']")
      assert has_element?(view, "article .absolute.right-2.top-2 #{delete_button}")
    end

    test "other tabs don't offer deletion", %{conn: conn, source: source} do
      media_item_fixture(source_id: source.id, media_filepath: nil)
      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "pending"))

      refute has_element?(view, "button[aria-label^='Delete ']")
      refute has_element?(view, "#delete-media-modal")
    end

    test "Delete Files removes the files and keeps the item downloadable", %{conn: conn, source: source} = ctx do
      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      view |> element("table button[aria-label='Delete #{ctx.media_item.title}']") |> render_click()
      assert render(view) =~ "Delete files for #{ctx.media_item.title}?"

      view |> element("#delete-media-files") |> render_click()

      media_item = Repo.reload!(ctx.media_item)
      refute File.exists?(ctx.media_item.media_filepath)
      refute media_item.media_filepath
      refute media_item.prevent_download
      assert has_element?(view, ".theme-toast-stack [role=status]", "Deleted the files for #{ctx.media_item.title}.")
      refute has_element?(view, "p[role=status]")
    end

    test "Delete Files and Ignore also prevents re-download", %{conn: conn, source: source} = ctx do
      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "downloaded"))

      view |> element("table button[aria-label='Delete #{ctx.media_item.title}']") |> render_click()
      view |> element("#delete-media-files-and-ignore") |> render_click()

      refute File.exists?(ctx.media_item.media_filepath)
      assert Repo.reload!(ctx.media_item).prevent_download
    end

    test "ignores delete events outside the Downloaded tab", %{conn: conn, source: source, media_item: media_item} do
      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(source, "other"))

      render_hook(view, "confirm_delete_media", %{"id" => media_item.id})
      render_hook(view, "delete_media", %{"id" => media_item.id, "prevent_download" => "true"})

      assert File.exists?(media_item.media_filepath)
      refute Repo.reload!(media_item).prevent_download
    end

    test "ignores media from another source", %{conn: conn, media_item: media_item} do
      other_source = source_fixture()
      {:ok, view, _html} = live_isolated(conn, MediaItemTableLive, session: create_session(other_source, "downloaded"))

      render_hook(view, "delete_media", %{"id" => media_item.id, "prevent_download" => "true"})

      assert File.exists?(media_item.media_filepath)
      refute Repo.reload!(media_item).prevent_download
    end
  end

  defp create_session(source, media_state \\ "pending") do
    %{"source_id" => source.id, "media_state" => media_state}
  end
end
