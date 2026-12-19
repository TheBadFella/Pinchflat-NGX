defmodule PinchflatWeb.Pages.JobQueueLiveTest do
  use PinchflatWeb.ConnCase

  import Ecto.Query, warn: false
  import Phoenix.LiveViewTest
  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Pages.JobQueueLive
  alias Pinchflat.FastIndexing.FastIndexingWorker
  alias Pinchflat.Downloading.MediaDownloadWorker

  describe "initial rendering" do
    test "shows stats cards", %{conn: conn} do
      {:ok, _view, html} = live_isolated(conn, JobQueueLive, session: %{})

      assert html =~ "Executing"
      assert html =~ "Available"
      assert html =~ "Scheduled"
      assert html =~ "Retryable"
    end

    test "shows no active jobs message when queue is empty", %{conn: conn} do
      {:ok, _view, html} = live_isolated(conn, JobQueueLive, session: %{})

      assert html =~ "No active or pending jobs"
    end

    test "shows available jobs when present", %{conn: conn} do
      source = source_fixture()
      {:ok, _task} = FastIndexingWorker.kickoff_with_task(source)

      {:ok, _view, html} = live_isolated(conn, JobQueueLive, session: %{})

      assert html =~ "Available Jobs"
      assert html =~ "Fast Indexing"
    end

    test "shows executing jobs when present", %{conn: conn} do
      source = source_fixture()
      {:ok, task} = FastIndexingWorker.kickoff_with_task(source)

      Oban.Job
      |> where([j], j.id == ^task.job_id)
      |> Repo.update_all(set: [state: "executing"])

      {:ok, _view, html} = live_isolated(conn, JobQueueLive, session: %{})

      assert html =~ "Executing Jobs"
    end

    test "shows subject and source ids alongside names", %{conn: conn} do
      source = source_fixture()
      media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)

      Oban.Job
      |> where([j], j.id == ^task.job_id)
      |> Repo.update_all(set: [state: "executing"])

      {:ok, _view, html} = live_isolated(conn, JobQueueLive, session: %{})

      assert html =~ "Media ##{media_item.id}"
      assert html =~ media_item.title
      assert html =~ "Source ##{source.id}"
      assert html =~ source.custom_name
    end

    test "shows periodic jobs from Oban cron config on the global view", %{conn: conn} do
      original_oban = Application.get_env(:pinchflat, Oban, [])

      updated_oban =
        Keyword.put(original_oban, :plugins, [
          {Oban.Plugins.Cron,
           crontab: [
             {"*/15 * * * *", Pinchflat.SponsorBlock.RefreshDispatcherWorker},
             {"@reboot", Pinchflat.Discovery.Worker},
             {"*/10 * * * *", Pinchflat.MediaWatch.DispatcherWorker}
           ]}
        ])

      Application.put_env(:pinchflat, Oban, updated_oban)
      on_exit(fn -> Application.put_env(:pinchflat, Oban, original_oban) end)

      {:ok, _view, html} = live_isolated(conn, JobQueueLive, session: %{})

      assert html =~ "Periodic Jobs"
      assert html =~ "Refresh Dispatcher"
      assert html =~ "*/15 * * * *"
      assert html =~ "Discovery"
      assert html =~ "@reboot"
      assert html =~ "On startup"
      assert html =~ "Media Watch Dispatcher"

      {:ok, _view, source_html} = live_isolated(conn, JobQueueLive, session: %{"source_id" => 123})
      refute source_html =~ "Periodic Jobs"
    end

    test "shows recently completed jobs including jobs without tasks", %{conn: conn} do
      now = DateTime.utc_now()
      attempted_at = DateTime.add(now, -5, :second)

      {:ok, job} =
        %Oban.Job{
          worker: "Pinchflat.SponsorBlock.RefreshDispatcherWorker",
          queue: "maintenance",
          state: "completed",
          attempt: 1,
          max_attempts: 3,
          attempted_at: attempted_at,
          completed_at: now,
          meta: %{"outcome" => "SponsorBlock chapters updated"}
        }
        |> Repo.insert()

      {:ok, _view, html} = live_isolated(conn, JobQueueLive, session: %{})

      assert html =~ "Recently Completed Jobs"
      assert html =~ "Refresh Dispatcher"
      assert html =~ "SponsorBlock chapters updated"
      assert html =~ "5.0s"
      assert job.state == "completed"
    end

    test "filters jobs to a single source when source_id is provided", %{conn: conn} do
      source = source_fixture()
      media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)

      other_source = source_fixture()
      other_media_item = media_item_fixture(source_id: other_source.id, media_filepath: nil)
      {:ok, other_task} = MediaDownloadWorker.kickoff_with_task(other_media_item)

      Oban.Job |> where([j], j.id in ^[task.job_id, other_task.job_id]) |> Repo.update_all(set: [state: "executing"])

      {:ok, _view, html} = live_isolated(conn, JobQueueLive, session: %{"source_id" => source.id})

      assert html =~ media_item.title
      refute html =~ other_media_item.title
    end
  end

  describe "job actions" do
    test "can cancel a job", %{conn: conn} do
      source = source_fixture()
      {:ok, task} = FastIndexingWorker.kickoff_with_task(source)

      {:ok, view, _html} = live_isolated(conn, JobQueueLive, session: %{})

      view
      |> element(".hidden.md\\:block button[phx-click='cancel_job'][phx-value-job-id='#{task.job_id}']")
      |> render_click()

      # Job should be cancelled
      job = Repo.get!(Oban.Job, task.job_id)
      assert job.state == "cancelled"
    end

    test "refresh button updates the view", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, JobQueueLive, session: %{})

      # Should not error
      html = view |> element("button[phx-click='refresh']") |> render_click()

      assert html =~ "Executing"
    end
  end

  describe "pubsub updates" do
    test "updates view when job:state changes", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, JobQueueLive, session: %{})

      # Create a job after the initial render
      source = source_fixture()
      {:ok, _task} = FastIndexingWorker.kickoff_with_task(source)

      # Trigger a refresh
      PinchflatWeb.Endpoint.broadcast("job:state", "change", nil)

      # Wait a moment for the view to process
      :timer.sleep(50)

      # Re-render should show the new job
      html = render(view)
      assert html =~ "Fast Indexing"
    end
  end
end
