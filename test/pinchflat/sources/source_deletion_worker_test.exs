defmodule Pinchflat.Sources.SourceDeletionWorkerTest do
  use Pinchflat.DataCase

  import ExUnit.CaptureLog
  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Sources
  alias Pinchflat.Sources.SourceDeletionWorker

  setup do
    stub(UserScriptRunnerMock, :run, fn _event_type, _data -> :ok end)

    {:ok, %{source: source_fixture()}}
  end

  describe "kickoff/3" do
    test "starts the worker", %{source: source} do
      assert [] = all_enqueued(worker: SourceDeletionWorker)
      assert {:ok, _} = SourceDeletionWorker.kickoff(source)
      assert [_] = all_enqueued(worker: SourceDeletionWorker)
    end

    test "can be called with additional job arguments", %{source: source} do
      job_args = %{"delete_files" => true}

      assert {:ok, _} = SourceDeletionWorker.kickoff(source, job_args)

      assert_enqueued(worker: SourceDeletionWorker, args: %{"id" => source.id, "delete_files" => true})
    end
  end

  describe "perform/1" do
    test "deletes the source but leaves the files", %{source: source} do
      media_item = media_item_with_attachments(%{source_id: source.id})

      perform_job(SourceDeletionWorker, %{"id" => source.id})

      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(source) end
      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(media_item) end
      assert File.exists?(media_item.media_filepath)
    end

    test "deletes the source and files if specified", %{source: source} do
      media_item = media_item_with_attachments(%{source_id: source.id})

      perform_job(SourceDeletionWorker, %{"id" => source.id, "delete_files" => true})

      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(source) end
      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(media_item) end
      refute File.exists?(media_item.media_filepath)
    end

    test "does not blow up if the record doesn't exist" do
      assert :ok = perform_job(SourceDeletionWorker, %{id: 0})
    end

    test "keeps marked_for_deletion_at on a non-final failure so retries remain pending", %{source: source} do
      media_dir = Application.fetch_env!(:pinchflat, :media_directory)
      blocking_dir = Path.join([media_dir, "blocking_dir_#{System.unique_integer([:positive])}"])
      File.mkdir_p!(blocking_dir)
      on_exit(fn -> File.rm_rf(blocking_dir) end)

      _item = media_item_fixture(%{source_id: source.id, media_filepath: blocking_dir})
      {:ok, marked} = Sources.update_source(source, %{marked_for_deletion_at: DateTime.utc_now()})

      assert {:error, {:file_delete_failed, ^blocking_dir, _reason}} =
               perform_job(SourceDeletionWorker, %{"id" => marked.id, "delete_files" => true},
                 attempt: 1,
                 max_attempts: 3
               )

      assert Repo.reload!(marked).marked_for_deletion_at != nil
    end

    test "final failed attempt clears marked_for_deletion_at and logs a warning", %{source: source} do
      media_dir = Application.fetch_env!(:pinchflat, :media_directory)
      blocking_dir = Path.join([media_dir, "blocking_dir_#{System.unique_integer([:positive])}"])
      File.mkdir_p!(blocking_dir)
      on_exit(fn -> File.rm_rf(blocking_dir) end)

      _item = media_item_fixture(%{source_id: source.id, media_filepath: blocking_dir})
      {:ok, marked} = Sources.update_source(source, %{marked_for_deletion_at: DateTime.utc_now()})

      log =
        with_warning_logs(fn ->
          assert {:error, {:file_delete_failed, ^blocking_dir, _reason}} =
                   perform_job(SourceDeletionWorker, %{"id" => marked.id, "delete_files" => true},
                     attempt: 3,
                     max_attempts: 3
                   )
        end)

      assert log =~ "clearing deletion mark"
      reloaded = Repo.reload!(marked)
      assert is_nil(reloaded.marked_for_deletion_at)
      assert Enum.any?(Sources.list_sources(), &(&1.id == marked.id))
    end

    test "final failed attempt clears marked_for_deletion_at when an unexpected exception is raised", %{source: source} do
      _item = media_item_with_attachments(%{source_id: source.id})
      {:ok, marked} = Sources.update_source(source, %{marked_for_deletion_at: DateTime.utc_now()})

      stub(UserScriptRunnerMock, :run, fn :media_deleted, _data ->
        raise "simulated deletion crash"
      end)

      log =
        with_warning_logs(fn ->
          assert_raise RuntimeError, "simulated deletion crash", fn ->
            perform_job(SourceDeletionWorker, %{"id" => marked.id, "delete_files" => true},
              attempt: 3,
              max_attempts: 3
            )
          end
        end)

      assert log =~ "clearing deletion mark"
      assert is_nil(Repo.reload!(marked).marked_for_deletion_at)
    end

    test "cannot delete source with files in two folders while :local_data is left paused by ReconcileWorker", %{
      source: source
    } do
      set_mox_global()
      media_dir = Application.fetch_env!(:pinchflat, :media_directory)
      old_file = Path.join([media_dir, "Old_Channel", "2026-01-01 - Old.mp4"])
      new_file = Path.join([media_dir, "OldChannel", "2026-02-01 - New.mp4"])
      Pinchflat.Utils.FilesystemUtils.write_p!(old_file, "old")
      Pinchflat.Utils.FilesystemUtils.write_p!(new_file, "new")

      old_item = media_item_fixture(%{source_id: source.id, media_filepath: old_file})
      _new_item = media_item_fixture(%{source_id: source.id, media_filepath: new_file})

      :ok = Supervisor.terminate_child(Pinchflat.Supervisor, Oban)
      await_oban_pg_scope_exit()

      on_exit(fn ->
        await_oban_pg_scope_exit()
        {:ok, _} = Supervisor.restart_child(Pinchflat.Supervisor, Oban)
      end)

      engine =
        if Pinchflat.Database.postgres?() do
          Oban.Engines.Basic
        else
          Oban.Engines.Lite
        end

      start_supervised!(
        {Oban,
         repo: Pinchflat.Repo,
         engine: engine,
         notifier: Oban.Notifiers.PG,
         queues: [local_data: 1, maintenance: 1],
         testing: :disabled}
      )

      assert %{paused: false} = Oban.check_queue(queue: :local_data)

      # Simulate an untrapped Task.async_stream crash inside ReconcileWorker apply
      # (reconcile_backfill_concurrency > 1 in prod), which kills ReconcileWorker via :EXIT
      # before with_paused_queues's `after` block can resume :local_data.
      original_concurrency = Application.get_env(:pinchflat, :reconcile_backfill_concurrency)
      Application.put_env(:pinchflat, :reconcile_backfill_concurrency, 2)
      on_exit(fn -> Application.put_env(:pinchflat, :reconcile_backfill_concurrency, original_concurrency) end)

      {:ok, plan} = Pinchflat.Reconciliation.create_plan(%{mode: :local, source_id: source.id, status: :ready})

      Pinchflat.Reconciliation.create_plan_items([
        %{
          reconcile_plan_id: plan.id,
          media_item_id: old_item.id,
          source_id: source.id,
          action: :backfill,
          attribute: "subtitles",
          to_path: Path.join([media_dir, "OldChannel", "2026-01-01 - Old.en.srt"]),
          status: :planned
        }
      ])

      # Make the child task exit abnormally inside PlanApplier's Task.async_stream.
      stub(YtDlpRunnerMock, :run, fn _url, :download_subtitles, _opts, _ot, _addl ->
        exit(:simulated_crash)
      end)

      reconcile_pid =
        spawn(fn ->
          perform_job(Pinchflat.Reconciliation.ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})
        end)

      ref = Process.monitor(reconcile_pid)
      assert_receive {:DOWN, ^ref, :process, ^reconcile_pid, _reason}, 2_000

      # Now delete the source + files; SourceController marks it and enqueues SourceDeletionWorker on :local_data.
      {:ok, marked_source} = Pinchflat.Sources.update_source(source, %{marked_for_deletion_at: DateTime.utc_now()})
      {:ok, _job} = SourceDeletionWorker.kickoff(marked_source, %{delete_files: true})

      # Give Oban time to drain :local_data once ReconcileWorker resumes queues.
      assert %{paused: false} = Oban.check_queue(queue: :local_data)
      wait_until(fn -> is_nil(Repo.get(Pinchflat.Sources.Source, source.id)) end, 3_000)

      assert_raise Ecto.NoResultsError, fn -> Pinchflat.Sources.get_source!(source.id) end
      refute File.exists?(old_file)
      refute File.exists?(new_file)
    end
  end

  defp with_warning_logs(fun) do
    previous_level = Logger.level()
    Logger.configure(level: :warning)

    try do
      capture_log([level: :warning], fun)
    after
      Logger.configure(level: previous_level)
    end
  end

  defp wait_until(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(50)
        do_wait_until(fun, deadline)
      else
        :timeout
      end
    end
  end
end
