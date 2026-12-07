defmodule Pinchflat.Reconciliation.ReconcileWorkerTest do
  use Pinchflat.DataCase

  import Pinchflat.SourcesFixtures

  alias Pinchflat.Repo
  alias Pinchflat.Reconciliation
  alias Pinchflat.Reconciliation.ReconcilePlan
  alias Pinchflat.Reconciliation.ReconcileWorker

  describe "kickoff_build/2" do
    test "creates a plan and enqueues a build job" do
      assert {:ok, _} = ReconcileWorker.kickoff_build(:local)

      assert [%ReconcilePlan{mode: :local, status: :building, source_id: nil}] = Repo.all(ReconcilePlan)
      assert [_job] = all_enqueued(worker: ReconcileWorker)
    end

    test "links the job to the source via a task when scoped" do
      source = source_fixture()

      assert {:ok, task} = ReconcileWorker.kickoff_build(:local, source)

      assert task.source_id == source.id
      assert [%ReconcilePlan{source_id: source_id}] = Repo.all(ReconcilePlan)
      assert source_id == source.id
    end

    test "deletes the plan when the job is a duplicate" do
      assert {:ok, _} = ReconcileWorker.kickoff_build(:local)
      assert {:error, :duplicate_job} = ReconcileWorker.kickoff_build(:local)

      assert [%ReconcilePlan{}] = Repo.all(ReconcilePlan)
    end

    test "marks older ready plans stale" do
      {:ok, old_plan} = Reconciliation.create_plan(%{mode: :local, status: :ready})

      assert {:ok, _} = ReconcileWorker.kickoff_build(:local)

      assert Repo.reload(old_plan).status == :stale
    end
  end

  describe "kickoff_apply/1" do
    test "refuses to apply a plan that isn't ready" do
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :building})

      assert {:error, :not_ready} = ReconcileWorker.kickoff_apply(plan)
    end

    test "enqueues an apply job for a ready plan" do
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :ready})

      assert {:ok, _} = ReconcileWorker.kickoff_apply(plan)
      assert [_job] = all_enqueued(worker: ReconcileWorker)
    end
  end

  describe "perform/1 (build)" do
    test "builds the plan and marks it ready" do
      source = source_fixture()
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, source_id: source.id, status: :building})

      assert :ok = perform_job(ReconcileWorker, %{"op" => "build", "plan_id" => plan.id})

      assert Repo.reload(plan).status == :ready
    end

    test "marks the plan failed and keeps queues unpaused when a builder task raises" do
      start_live_oban_queues()
      item = media_item_with_stored_metadata()
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, source_id: item.source_id, status: :building})

      stub(YtDlpRunnerMock, :run, fn _url, :predict_filepath_from_metadata, _opts, _ot, _addl ->
        raise "simulated builder crash"
      end)

      assert {:error, message} = perform_job(ReconcileWorker, %{"op" => "build", "plan_id" => plan.id})
      assert message =~ "simulated builder crash"

      reloaded = Repo.reload!(plan)
      assert reloaded.status == :failed
      assert reloaded.error_message =~ "simulated builder crash"
      assert %{paused: false} = Oban.check_queue(queue: :local_data)
    end

    for mode <- [:throw, :linked_exit] do
      test "marks the plan failed and keeps queues unpaused on #{mode}" do
        start_live_oban_queues()
        item = media_item_with_stored_metadata()
        {:ok, plan} = Reconciliation.create_plan(%{mode: :local, source_id: item.source_id, status: :building})
        crash_mode = unquote(mode)

        stub(YtDlpRunnerMock, :run, fn _url, :predict_filepath_from_metadata, _opts, _ot, _addl ->
          trigger_crash(crash_mode)
        end)

        assert {:error, _message} = perform_job(ReconcileWorker, %{"op" => "build", "plan_id" => plan.id})
        assert Repo.reload!(plan).status == :failed
        assert %{paused: false} = Oban.check_queue(queue: :local_data)
      end
    end
  end

  describe "perform/1 (apply)" do
    test "applies a ready plan" do
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :ready})

      assert :ok = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})

      assert Repo.reload(plan).status == :applied
    end

    test "cancels when the plan is not ready" do
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :stale})

      assert {:cancel, message} = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})
      assert message =~ "only a ready or resuming plan can be applied"
    end

    test "resumes an interrupted apply (plan left in :applying)" do
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :applying})

      assert :ok = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})

      assert Repo.reload(plan).status == :applied
    end

    test "cancels apply when legacy migration review is pending" do
      test_state_file =
        Path.join(System.tmp_dir!(), "reconcile_test_#{System.unique_integer([:positive])}.json")

      Application.put_env(:pinchflat, :legacy_migration_state_path, test_state_file)
      Pinchflat.LegacyMigrationFixtures.pending_migration_fixture()

      on_exit(fn ->
        Application.delete_env(:pinchflat, :legacy_migration_state_path)
        File.rm(test_state_file)
      end)

      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :ready})

      assert {:cancel, message} = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})
      assert message =~ "cannot be applied while legacy migration review is pending"
    end

    test "returns a renamed-channel plan to :ready on wait timeout and applies it once clear" do
      media_dir = Application.fetch_env!(:pinchflat, :media_directory)

      profile =
        Pinchflat.ProfilesFixtures.media_profile_fixture(%{
          output_path_template: "/{{ channel }}/{{ upload_yyyy_mm_dd }} - {{ title }}.{{ ext }}"
        })

      source = source_fixture(%{media_profile_id: profile.id, custom_name: "OldChannel"})
      old_file = Path.join([media_dir, "Old_Channel", "2026-01-01 - Old Video.mp4"])
      Pinchflat.Utils.FilesystemUtils.write_p!(old_file, "video")

      item =
        Pinchflat.MediaFixtures.media_item_fixture(%{
          source_id: source.id,
          title: "Old Video",
          media_filepath: old_file,
          uploaded_at: ~U[2026-01-01 00:00:00Z]
        })

      item = Repo.preload(item, :metadata)

      metadata_filepath =
        Pinchflat.Metadata.MetadataFileHelpers.compress_and_store_metadata_for(item, %{
          "id" => item.media_id,
          "title" => "Old Video",
          "channel" => "OldChannel",
          "upload_date" => "20260101"
        })

      {:ok, _item} =
        Pinchflat.Media.update_media_item(item, %{
          metadata: %{metadata_filepath: metadata_filepath, thumbnail_filepath: "/tmp/thumb.jpg"}
        })

      new_target = Path.join([media_dir, "OldChannel", "2026-01-01 - Old Video.mp4"])

      stub(YtDlpRunnerMock, :run, fn _url, :predict_filepath_from_metadata, _opts, _ot, _addl ->
        {:ok, ~s({"filename":"#{new_target}"})}
      end)

      assert {:ok, build_task} = ReconcileWorker.kickoff_build(:local, source)
      build_job = Repo.get!(Oban.Job, build_task.job_id)
      assert :ok = perform_job(ReconcileWorker, build_job.args)
      Repo.update_all(from(j in Oban.Job, where: j.id == ^build_job.id), set: [state: "completed"])

      plan = Reconciliation.latest_plan()
      assert plan.status == :ready
      assert plan.move_count == 1

      # An unrelated executing job (e.g., stuck or long-running indexing job) blocks apply indefinitely.
      {:ok, other_job} = Oban.insert(Pinchflat.JobFixtures.TestJobWorker.new(%{}))
      Repo.update_all(from(j in Oban.Job, where: j.id == ^other_job.id), set: [state: "executing"])

      assert {:ok, apply_task} = ReconcileWorker.kickoff_apply(plan)
      apply_job = Repo.get!(Oban.Job, apply_task.job_id)

      task = Task.async(fn -> perform_job(ReconcileWorker, apply_job.args) end)

      result =
        try do
          Task.yield(task, 200) || Task.shutdown(task, :brutal_kill)
        after
          Task.shutdown(task, :brutal_kill)
        end

      assert {:ok, {:error, message}} = result
      assert message =~ "TestJobWorker"
      assert message =~ "stopped before moving any files"
      reloaded = Repo.reload!(plan)
      assert reloaded.status == :ready
      assert reloaded.error_message =~ "TestJobWorker"
      assert reloaded.error_message =~ "stopped before moving any files"
      assert File.exists?(old_file)
      refute File.exists?(new_target)

      # Once the blocking job finishes, the user can apply the same plan without rescanning.
      Repo.update_all(from(j in Oban.Job, where: j.id == ^other_job.id), set: [state: "completed"])
      Repo.update_all(from(j in Oban.Job, where: j.id == ^apply_job.id), set: [state: "discarded"])

      assert {:ok, retry_task} = ReconcileWorker.kickoff_apply(reloaded)
      retry_job = Repo.get!(Oban.Job, retry_task.job_id)
      assert :ok = perform_job(ReconcileWorker, retry_job.args)

      applied = Repo.reload!(plan)
      assert applied.status == :applied
      assert is_nil(applied.error_message)
      assert File.exists?(new_target)
      refute File.exists?(old_file)
    end

    test "wait timeout returns the plan to ready, names the waiting worker, and resumes paused queues" do
      start_live_oban_queues()
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :ready})

      {:ok, other_job} = Oban.insert(Pinchflat.JobFixtures.TestJobWorker.new(%{}))
      Repo.update_all(from(j in Oban.Job, where: j.id == ^other_job.id), set: [state: "executing"])

      assert {:error, message} = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})
      assert message =~ "TestJobWorker"
      assert message =~ "stopped before moving any files"

      reloaded = Repo.reload!(plan)
      assert reloaded.status == :ready
      assert reloaded.error_message =~ "TestJobWorker"
      assert %{paused: false} = Oban.check_queue(queue: :local_data)
    end

    test "clears a previous wait-timeout error_message when apply starts" do
      {:ok, plan} =
        Reconciliation.create_plan(%{
          mode: :local,
          status: :ready,
          error_message:
            "Apply waited 30 minutes for TestJobWorker to finish and stopped before moving any files. Apply again when they are done."
        })

      assert :ok = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})

      reloaded = Repo.reload!(plan)
      assert reloaded.status == :applied
      assert is_nil(reloaded.error_message)
    end

    test "marks the plan failed and resumes queues when apply raises" do
      start_live_oban_queues()
      source = source_fixture()
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, source_id: source.id, status: :ready})

      Reconciliation.create_plan_items([
        %{
          reconcile_plan_id: plan.id,
          source_id: source.id,
          action: :move,
          attribute: "unsupported_source_attribute",
          from_path: "/tmp/old",
          to_path: "/tmp/new",
          status: :planned
        }
      ])

      assert {:error, message} = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})
      assert message != ""
      assert Repo.reload!(plan).status == :failed
      assert %{paused: false} = Oban.check_queue(queue: :local_data)
    end

    test "continues and finishes in :applied while resuming queues when an applier group exits" do
      start_live_oban_queues()
      set_reconcile_concurrency(2)

      media_dir = Application.fetch_env!(:pinchflat, :media_directory)
      source = source_fixture()

      crashing_item = Pinchflat.MediaFixtures.media_item_fixture(%{source_id: source.id})
      good_file = Path.join([media_dir, "good_source_#{System.unique_integer([:positive])}.mp4"])
      good_target = Path.join([media_dir, "good_target_#{System.unique_integer([:positive])}.mp4"])
      Pinchflat.Utils.FilesystemUtils.write_p!(good_file, "video")
      good_item = Pinchflat.MediaFixtures.media_item_fixture(%{source_id: source.id, media_filepath: good_file})

      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, source_id: source.id, status: :ready})

      Reconciliation.create_plan_items([
        %{
          reconcile_plan_id: plan.id,
          media_item_id: crashing_item.id,
          source_id: source.id,
          action: :backfill,
          attribute: "subtitles",
          from_path: nil,
          to_path: Path.join([media_dir, "crash.en.srt"]),
          status: :planned
        },
        %{
          reconcile_plan_id: plan.id,
          media_item_id: good_item.id,
          source_id: source.id,
          action: :move,
          attribute: "media",
          from_path: good_file,
          to_path: good_target,
          status: :planned
        }
      ])

      stub(YtDlpRunnerMock, :run, fn _url, :download_subtitles, _opts, _ot, _addl ->
        exit(:simulated_applier_exit)
      end)

      assert :ok = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})

      reloaded = Repo.reload!(plan)
      assert reloaded.status == :applied
      assert reloaded.error_count == 1
      assert File.exists?(good_target)
      assert %{paused: false} = Oban.check_queue(queue: :local_data)
    end

    test "resumes paused queues and ends plan in terminal state on throw or linked exit during apply" do
      start_live_oban_queues()
      set_reconcile_concurrency(2)

      media_dir = Application.fetch_env!(:pinchflat, :media_directory)
      source = source_fixture()
      item1 = Pinchflat.MediaFixtures.media_item_fixture(%{source_id: source.id})
      item2 = Pinchflat.MediaFixtures.media_item_fixture(%{source_id: source.id})

      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, source_id: source.id, status: :ready})

      Reconciliation.create_plan_items([
        %{
          reconcile_plan_id: plan.id,
          media_item_id: item1.id,
          source_id: source.id,
          action: :backfill,
          attribute: "subtitles",
          to_path: Path.join([media_dir, "throw_#{item1.id}.en.srt"]),
          status: :planned
        },
        %{
          reconcile_plan_id: plan.id,
          media_item_id: item2.id,
          source_id: source.id,
          action: :backfill,
          attribute: "thumbnail",
          to_path: Path.join([media_dir, "linked_#{item2.id}.jpg"]),
          status: :planned
        }
      ])

      stub(YtDlpRunnerMock, :run, fn
        _url, :download_subtitles, _opts, _ot, _addl ->
          throw(:simulated_applier_throw)

        _url, :download_thumbnail, _opts, _ot, _addl ->
          spawn_link(fn -> exit(:simulated_linked_applier_exit) end)
          Process.sleep(100)
      end)

      assert :ok = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})

      reloaded = Repo.reload!(plan)
      assert reloaded.status == :applied
      assert reloaded.error_count == 2
      assert %{paused: false} = Oban.check_queue(queue: :local_data)
    end
  end

  defp trigger_crash(:throw), do: throw(:simulated_build_throw)

  defp trigger_crash(:linked_exit) do
    spawn_link(fn -> exit(:simulated_linked_build_exit) end)
    Process.sleep(100)
  end

  defp media_item_with_stored_metadata do
    media_dir = Application.fetch_env!(:pinchflat, :media_directory)
    source = source_fixture()
    media_file = Path.join([media_dir, "media_#{System.unique_integer([:positive])}.mp4"])
    Pinchflat.Utils.FilesystemUtils.write_p!(media_file, "video")

    item =
      Pinchflat.MediaFixtures.media_item_fixture(%{
        source_id: source.id,
        media_filepath: media_file
      })
      |> Repo.preload(:metadata)

    metadata_filepath =
      Pinchflat.Metadata.MetadataFileHelpers.compress_and_store_metadata_for(item, %{
        "id" => item.media_id,
        "title" => item.title,
        "upload_date" => "20260101"
      })

    {:ok, item} =
      Pinchflat.Media.update_media_item(item, %{
        metadata: %{metadata_filepath: metadata_filepath, thumbnail_filepath: "/tmp/thumb.jpg"}
      })

    item
  end

  defp set_reconcile_concurrency(value) do
    original = Application.get_env(:pinchflat, :reconcile_backfill_concurrency)
    Application.put_env(:pinchflat, :reconcile_backfill_concurrency, value)
    on_exit(fn -> Application.put_env(:pinchflat, :reconcile_backfill_concurrency, original) end)
  end

  defp start_live_oban_queues do
    set_mox_global()
    :ok = Supervisor.terminate_child(Pinchflat.Supervisor, Oban)
    await_oban_pg_scope_exit()

    on_exit(fn ->
      await_oban_pg_scope_exit()
      {:ok, _} = Supervisor.restart_child(Pinchflat.Supervisor, Oban)
    end)

    {engine, notifier} =
      if Pinchflat.Database.postgres?() do
        {Oban.Engines.Basic, Oban.Notifiers.Postgres}
      else
        {Oban.Engines.Lite, Oban.Notifiers.PG}
      end

    start_supervised!(
      {Oban,
       repo: Pinchflat.Repo,
       engine: engine,
       notifier: notifier,
       queues: [local_data: 1, maintenance: 1],
       testing: :disabled}
    )
  end
end
