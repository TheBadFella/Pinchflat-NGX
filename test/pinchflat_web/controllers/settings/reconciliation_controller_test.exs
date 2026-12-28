defmodule PinchflatWeb.Settings.ReconciliationControllerTest do
  use PinchflatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Repo
  alias Pinchflat.Reconciliation
  alias Pinchflat.Reconciliation.ReconcilePlan
  alias Pinchflat.Reconciliation.ReconcileWorker

  describe "show" do
    test "renders the page", %{conn: conn} do
      conn = get(conn, ~p"/reconciliation")

      assert html_response(conn, 200) =~ "Scan and Build Plan"
    end

    test "renders with an existing plan and a preselected source", %{conn: conn} do
      source = source_fixture()
      {:ok, _plan} = Reconciliation.create_plan(%{mode: :local, source_id: source.id, status: :ready})

      conn = get(conn, ~p"/reconciliation?source_id=#{source.id}")

      assert html_response(conn, 200) =~ "Past Runs"
    end
  end

  describe "build" do
    test "starts a dry run and redirects", %{conn: conn} do
      conn = post(conn, ~p"/reconciliation", plan: %{mode: "local", source_id: "all"})

      assert redirected_to(conn) == ~p"/reconciliation"
      assert conn.assigns[:flash]["info"] =~ "Scan started"
      assert [%ReconcilePlan{source_id: nil, mode: :local}] = Repo.all(ReconcilePlan)
    end

    test "scopes the run to a source when given", %{conn: conn} do
      source = source_fixture()

      post(conn, ~p"/reconciliation", plan: %{mode: "full", source_id: to_string(source.id)})

      assert [%ReconcilePlan{mode: :full, source_id: source_id}] = Repo.all(ReconcilePlan)
      assert source_id == source.id
    end

    test "shows an error when a run is already queued", %{conn: conn} do
      {:ok, _} = ReconcileWorker.kickoff_build(:local)

      conn = post(conn, ~p"/reconciliation", plan: %{mode: "local", source_id: "all"})

      assert conn.assigns[:flash]["error"] =~ "already queued or running"
    end
  end

  for poster_state <- [:identical, :different] do
    @tag :tmp_dir
    test "uses existing source artifacts after channel ID resolution with #{poster_state} artwork",
         %{conn: conn, tmp_dir: tmp_dir} do
      profile = Pinchflat.ProfilesFixtures.media_profile_fixture(%{download_nfo: true, download_source_images: true})

      source =
        source_fixture(%{
          media_profile_id: profile.id,
          collection_type: :channel,
          collection_id: "UCfixed507",
          owner_channel_id: "UCfixed507"
        })

      legacy = Path.join(tmp_dir, "Channel [NA]")
      destination = Path.join(tmp_dir, "Channel [UCfixed507]")
      old_nfo = Path.join(legacy, "tvshow.nfo")
      old_poster = Path.join(legacy, "poster.jpg")
      new_nfo = Path.join(destination, "tvshow.nfo")
      new_poster = Path.join(destination, "poster.jpg")
      Pinchflat.Utils.FilesystemUtils.write_p!(old_nfo, "<tvshow/>")
      Pinchflat.Utils.FilesystemUtils.write_p!(new_nfo, "<tvshow/>")
      old_poster_bytes = if unquote(poster_state) == :identical, do: "new poster", else: "old poster"
      Pinchflat.Utils.FilesystemUtils.write_p!(old_poster, old_poster_bytes)
      Pinchflat.Utils.FilesystemUtils.write_p!(new_poster, "new poster")

      {:ok, source} =
        Pinchflat.Sources.update_source(
          source,
          %{series_directory: legacy, nfo_filepath: old_nfo, poster_filepath: old_poster},
          run_post_commit_tasks: false
        )

      item =
        %{source_id: source.id}
        |> Pinchflat.MediaFixtures.media_item_with_attachments()
        |> Repo.preload(:metadata)

      metadata_path =
        Pinchflat.Metadata.MetadataFileHelpers.compress_and_store_metadata_for(item, %{
          "id" => item.media_id,
          "title" => item.title,
          "upload_date" => "20240101"
        })

      {:ok, _item} =
        Pinchflat.Media.update_media_item(item, %{
          metadata: %{metadata_filepath: metadata_path, thumbnail_filepath: item.thumbnail_filepath}
        })

      predicted_path = Path.join([destination, "Season 2024", "video.mp4"])

      stub(YtDlpRunnerMock, :run, fn _, :predict_filepath_from_metadata, _, _, _ ->
        {:ok, Jason.encode!(%{filename: predicted_path})}
      end)

      params = %{mode: "local", source_id: to_string(source.id)}
      post(conn, ~p"/reconciliation", plan: params)
      assert %{success: 1} = Oban.drain_queue(queue: :maintenance)
      assert [original] = Reconciliation.list_plans()
      assert original.collision_count == 2

      post(recycle(conn), ~p"/reconciliation", plan: Map.put(params, :adopt_source_artifacts, "true"))
      assert %{success: 1} = Oban.drain_queue(queue: :maintenance)
      assert [plan, _original] = Reconciliation.list_plans()
      assert plan.collision_count == 0
      assert %{adopt: 2} = Reconciliation.count_plan_items_by_action(plan)
      assert {:ok, _view, html} = live_isolated(recycle(conn), Pinchflat.Settings.ReconcilePlanLive)
      assert html =~ "Apply This Plan"
      assert html =~ "Use the file already at the destination"

      post(recycle(conn), ~p"/reconciliation/apply/#{plan.id}")
      assert %{success: 1} = Oban.drain_queue(queue: :maintenance)
      assert Repo.reload!(plan).status == :applied

      source = Repo.reload!(source)
      assert source.series_directory == destination
      assert source.nfo_filepath == new_nfo
      assert source.poster_filepath == new_poster
      assert File.read!(new_nfo) == "<tvshow/>"
      assert File.read!(new_poster) == "new poster"

      if unquote(poster_state) == :identical do
        refute File.exists?(legacy)
      else
        assert File.read!(old_poster) == "old poster"
      end

      refute File.exists?(old_nfo)

      post(recycle(conn), ~p"/reconciliation", plan: params)
      assert %{success: 1} = Oban.drain_queue(queue: :maintenance)
      assert [rescanned | _] = Reconciliation.list_plans()
      assert rescanned.collision_count == 0
      refute Map.has_key?(Reconciliation.count_plan_items_by_action(rescanned), :adopt)
    end
  end

  describe "apply" do
    test "kicks off the apply job for a ready plan", %{conn: conn} do
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :ready})

      conn = post(conn, ~p"/reconciliation/apply/#{plan.id}")

      assert redirected_to(conn) == ~p"/reconciliation"
      assert conn.assigns[:flash]["info"] =~ "Applying the plan"
    end

    test "shows an error for a stale plan", %{conn: conn} do
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :stale})

      conn = post(conn, ~p"/reconciliation/apply/#{plan.id}")

      assert conn.assigns[:flash]["error"] =~ "no longer be applied"
    end
  end

  describe "ReconcilePlanLive" do
    @tag :tmp_dir
    test "shows the blocking worker during a Local only apply and the final file result", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      source = source_fixture()
      from_path = Path.join(tmp_dir, "old.jpg")
      to_path = Path.join(tmp_dir, "new.jpg")
      File.write!(from_path, "poster")

      {:ok, source} =
        Pinchflat.Sources.update_source(source, %{poster_filepath: from_path}, run_post_commit_tasks: false)

      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :ready, source_id: source.id, move_count: 1})

      assert 1 =
               Reconciliation.create_plan_items([
                 %{
                   reconcile_plan_id: plan.id,
                   source_id: source.id,
                   action: :move,
                   attribute: "source_poster",
                   status: :planned,
                   from_path: from_path,
                   to_path: to_path
                 }
               ])

      prior_timeout = Application.fetch_env!(:pinchflat, :reconcile_wait_timeout_ms)
      Application.put_env(:pinchflat, :reconcile_wait_timeout_ms, 5_000)
      on_exit(fn -> Application.put_env(:pinchflat, :reconcile_wait_timeout_ms, prior_timeout) end)

      {:ok, blocker} = Oban.insert(Pinchflat.JobFixtures.TestJobWorker.new(%{}))
      blocker = Repo.update!(Ecto.Changeset.change(blocker, state: "executing"))

      conn = post(conn, ~p"/reconciliation/apply/#{plan.id}")
      assert redirected_to(conn) == ~p"/reconciliation"
      [job] = all_enqueued(worker: ReconcileWorker)
      job = Repo.update!(Ecto.Changeset.change(job, state: "executing", attempted_at: DateTime.utc_now()))
      task = Task.async(fn -> ReconcileWorker.perform(job) end)

      try do
        assert {:ok, view, _html} = live_isolated(recycle(conn), Pinchflat.Settings.ReconcilePlanLive)

        assert eventually(fn ->
                 send(view.pid, :tick)
                 render(view) =~ "Waiting for running jobs to finish: TestJobWorker"
               end)

        refute has_element?(view, "[role=progressbar]")
        assert File.exists?(from_path)
        refute File.exists?(to_path)

        Repo.update!(Ecto.Changeset.change(blocker, state: "completed"))
        assert :ok = Task.await(task)
        send(view.pid, :tick)

        assert has_element?(view, "#reconcile-plan-status", "Applied")
        assert Repo.reload!(source).poster_filepath == to_path
        assert File.read!(to_path) == "poster"
        refute File.exists?(from_path)
      after
        Task.shutdown(task, :brutal_kill)
      end
    end

    test "keeps refreshing via tick while a plan is building", %{conn: conn} do
      original_interval = Application.get_env(:pinchflat, :reconcile_poll_interval_ms)
      Application.put_env(:pinchflat, :reconcile_poll_interval_ms, 20)

      on_exit(fn ->
        if original_interval do
          Application.put_env(:pinchflat, :reconcile_poll_interval_ms, original_interval)
        else
          Application.delete_env(:pinchflat, :reconcile_poll_interval_ms)
        end
      end)

      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :building})
      {:ok, view, html} = live_isolated(conn, Pinchflat.Settings.ReconcilePlanLive)

      assert html =~ "Scan in progress"

      {:ok, _} = Reconciliation.update_plan(plan, %{status: :ready, move_count: 2})

      Process.sleep(100)
      refreshed = render(view)

      assert refreshed =~ "Ready to review"
      assert refreshed =~ "Apply This Plan"
    end

    test "shows a wait-timeout message while ready and clears it when apply starts", %{conn: conn} do
      timeout_message =
        "Apply waited 30 minutes for TestJobWorker to finish and stopped before moving any files. Apply again when they are done."

      {:ok, plan} =
        Reconciliation.create_plan(%{
          mode: :local,
          status: :ready,
          move_count: 1,
          error_message: timeout_message
        })

      {:ok, view, html} = live_isolated(conn, Pinchflat.Settings.ReconcilePlanLive)

      assert html =~ timeout_message
      assert html =~ "Apply This Plan"

      {:ok, _} = Reconciliation.update_plan(plan, %{status: :applying, error_message: nil})
      send(view.pid, :tick)
      applying_html = render(view)

      refute applying_html =~ timeout_message
      assert applying_html =~ "Preparing to apply"
    end

    test "shows completed actions only once the worker is processing files", %{conn: conn} do
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :ready, move_count: 2})
      {:ok, job} = ReconcileWorker.kickoff_apply(plan)

      {:ok, _plan} = Reconciliation.update_plan(plan, %{status: :applying})

      Repo.update!(
        Ecto.Changeset.change(job,
          state: "executing",
          attempted_at: DateTime.add(DateTime.utc_now(), -64),
          meta: %{"reconcile_stage" => "processing"}
        )
      )

      assert 2 =
               Reconciliation.create_plan_items(
                 Enum.map([:done, :planned], fn status ->
                   %{reconcile_plan_id: plan.id, action: :move, attribute: "media", status: status}
                 end)
               )

      assert {:ok, view, html} = live_isolated(conn, Pinchflat.Settings.ReconcilePlanLive)
      assert has_element?(view, "#reconcile-plan-status", "Processing files")
      assert html =~ "Elapsed time: 1m"
      assert html =~ "1 of 2 actions finished (50%)"
      assert has_element?(view, ~s([role="progressbar"][aria-valuenow="50"]))
    end
  end

  defp eventually(check, attempts \\ 50)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    if check.() do
      true
    else
      Process.sleep(20)
      eventually(check, attempts - 1)
    end
  end
end
