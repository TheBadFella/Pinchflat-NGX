defmodule Pinchflat.Reconciliation.ReconcileWorker do
  @moduledoc false

  use Oban.Worker,
    # Reconciliation and database maintenance both pause every queue and wait
    # for executing jobs. They must share this single-concurrency queue: if
    # they started together, each would see the other as executing and wait
    # forever.
    queue: :maintenance,
    # Dedupe on worker alone (not args) so a build and an apply can't run
    # alongside each other — either would invalidate the other's view of disk
    unique: [period: :infinity, states: :incomplete, fields: [:worker, :queue]],
    max_attempts: 1,
    tags: ["maintenance", "reconciliation", "show_in_dashboard"]

  import Ecto.Query, warn: false

  require Logger

  alias __MODULE__
  alias Pinchflat.Repo
  alias Pinchflat.Tasks
  alias Pinchflat.Sources
  alias Pinchflat.Reconciliation
  alias Pinchflat.Reconciliation.PlanBuilder
  alias Pinchflat.Reconciliation.PlanApplier
  alias Pinchflat.Diagnostics.QueueDiagnostics

  @doc """
  Enqueues a dry-run plan build. Any still-reviewable older plans are marked
  stale first — only the newest plan can be applied. When scoped to a source,
  the job is linked to it via a Task so it shows in the source's task list.

  Returns {:ok, %Oban.Job{} | %Task{}} | {:error, :duplicate_job} | {:error, %Ecto.Changeset{}}
  """
  def kickoff_build(mode, source \\ nil, opts \\ []) do
    Reconciliation.mark_ready_plans_stale()

    {:ok, plan} =
      Reconciliation.create_plan(%{
        mode: mode,
        source_id: source && source.id,
        status: :building
      })

    args = %{
      "op" => "build",
      "plan_id" => plan.id,
      "adopt_source_artifacts" => Keyword.get(opts, :adopt_source_artifacts, false)
    }

    result =
      if source do
        args |> ReconcileWorker.new() |> Tasks.create_job_with_task(source)
      else
        Repo.insert_unique_job(ReconcileWorker.new(args))
      end

    # A deduped/failed insert would otherwise strand the plan in `building`
    case result do
      {:ok, _} -> result
      {:duplicate, _job} -> handle_failed_insert(plan, {:error, :duplicate_job})
      err -> handle_failed_insert(plan, err)
    end
  end

  defp handle_failed_insert(plan, err) do
    Repo.delete(plan)
    err
  end

  @doc """
  Enqueues the apply run for a reviewed (ready) plan.

  Returns {:ok, %Oban.Job{} | %Task{}} | {:error, :duplicate_job | :not_ready} | {:error, %Ecto.Changeset{}}
  """
  def kickoff_apply(plan) do
    if plan.status == :ready do
      args = %{"op" => "apply", "plan_id" => plan.id}
      source = plan.source_id && Sources.get_source!(plan.source_id)

      result =
        if source do
          args |> ReconcileWorker.new() |> Tasks.create_job_with_task(source)
        else
          Repo.insert_unique_job(ReconcileWorker.new(args))
        end

      case result do
        {:duplicate, _job} -> {:error, :duplicate_job}
        other -> other
      end
    else
      {:error, :not_ready}
    end
  end

  @doc """
  Returns the latest stage of the executing apply for the given plan, or nil.
  """
  def running_apply(plan_id) do
    worker = Oban.Worker.to_string(__MODULE__)

    Oban.Job
    |> where([j], j.state == "executing" and j.worker == ^worker)
    |> select([j], {j.args, j.meta, j.attempted_at})
    |> Repo.all()
    |> Enum.find_value(fn
      {%{"op" => "apply", "plan_id" => ^plan_id}, meta, started_at} ->
        %{stage: meta["reconcile_stage"], blockers: meta["reconcile_blockers"], started_at: started_at}

      _ ->
        nil
    end)
  end

  @doc """
  Builds a plan's items (the dry run — read-only on the filesystem) or applies
  a reviewed plan. Applying reserves a quiet window first: all job queues are
  paused and the worker waits for other executing jobs to finish, so nothing
  can race the file moves and `*_filepath` column updates. Queues are resumed
  in an `after` block, and pause state is in-memory so a crash can't leave
  them stuck paused.

  Returns :ok | {:cancel, binary()} | {:error, any()}
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"op" => "build", "plan_id" => plan_id} = args}) do
    plan = Reconciliation.get_plan!(plan_id)

    opts = [adopt_source_artifacts: args["adopt_source_artifacts"] == true]

    case run_supervised_task(fn -> PlanBuilder.build_plan_items(plan, opts) end) do
      {:ok, {:ok, built_plan}} ->
        {:ok, _} = Reconciliation.update_plan(built_plan, %{status: :ready})
        :ok

      {:ok, err} ->
        message = format_error(err)
        fail_plan(plan, message)

      {:exit, reason} ->
        detail = Reconciliation.format_exit_reason(reason)
        Logger.error("Reconcile build failed for plan ##{plan_id}: #{detail}")
        fail_plan(plan, "Reconcile scan failed: #{detail}")
    end
  rescue
    exception ->
      record_plan_failure(plan_id, exception, __STACKTRACE__)
  catch
    kind, reason ->
      record_plan_catch(plan_id, kind, reason)
  end

  def perform(%Oban.Job{args: %{"op" => "apply", "plan_id" => plan_id}} = job) do
    if Pinchflat.LegacyMigration.legacy_migration_pending?() do
      {:cancel, "Plan ##{plan_id} cannot be applied while legacy migration review is pending"}
    else
      plan = Reconciliation.get_plan!(plan_id)

      # `:applying` means a previous run was interrupted (eg: an ungraceful shutdown
      # left the plan mid-apply). Resuming is safe: `apply_plan/1` only touches rows
      # still `:planned` and skips anything stale, so it finishes exactly the work the
      # interrupted run didn't reach without redoing what already landed.
      if plan.status in [:ready, :applying] do
        record_apply_stage(job, "preparing")
        {:ok, plan} = Reconciliation.update_plan(plan, %{status: :applying, error_message: nil})

        with_paused_queues(fn ->
          run_apply(plan, job)
        end)
      else
        {:cancel, "Plan ##{plan_id} is #{plan.status} — only a ready or resuming plan can be applied"}
      end
    end
  rescue
    exception ->
      record_plan_failure(plan_id, exception, __STACKTRACE__)
  catch
    kind, reason ->
      record_plan_catch(plan_id, kind, reason)
  end

  defp run_apply(plan, job) do
    case run_supervised_task(fn ->
           with :ok <- wait_for_other_running_jobs(job) do
             record_apply_stage(job, "processing")
             PlanApplier.apply_plan(plan)
           end
         end) do
      {:ok, {:ok, _applied_plan}} ->
        :ok

      {:ok, {:wait_timeout, message}} ->
        Logger.warning("Reconcile apply paused for plan ##{plan.id}: #{message}")
        {:ok, _} = Reconciliation.update_plan(plan, %{status: :ready, error_message: message})
        {:error, message}

      {:ok, err} ->
        fail_plan(plan, format_error(err))

      {:exit, reason} ->
        detail = Reconciliation.format_exit_reason(reason)
        Logger.error("Reconcile apply failed for plan ##{plan.id}: #{detail}")
        fail_plan(plan, "Reconcile apply failed: #{detail}")
    end
  end

  # Run build/apply work in an unlinked supervised task so child crashes, throws,
  # or linked process exits cannot kill the Oban worker around `after` cleanup.
  defp run_supervised_task(fun) do
    task = Task.Supervisor.async_nolink(Pinchflat.Reconciliation.TaskSupervisor, fun)
    ref = task.ref

    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {:ok, result}

      {:DOWN, ^ref, :process, _pid, reason} ->
        {:exit, reason}
    end
  end

  defp fail_plan(plan, message) do
    {:ok, _} = Reconciliation.update_plan(plan, %{status: :failed, error_message: message})
    {:error, message}
  end

  defp format_error({:error, reason}) when is_binary(reason), do: reason
  defp format_error({:error, reason}), do: inspect(reason)
  defp format_error(other), do: inspect(other)

  defp record_plan_failure(plan_id, exception, stacktrace) do
    message = Exception.message(exception)
    Logger.error("Reconcile failed for plan ##{plan_id}: #{Exception.format(:error, exception, stacktrace)}")

    mark_plan_failed(plan_id, message)
    {:error, message}
  end

  defp record_plan_catch(plan_id, kind, reason) do
    message = Reconciliation.format_exit_reason({reason, []})
    Logger.error("Reconcile failed for plan ##{plan_id} (#{kind}): #{message}")

    mark_plan_failed(plan_id, "Reconcile failed (#{kind}): #{message}")
    {:error, message}
  end

  defp mark_plan_failed(plan_id, message) do
    plan = Repo.get(Reconciliation.ReconcilePlan, plan_id)

    if plan do
      {:ok, _} = Reconciliation.update_plan(plan, %{status: :failed, error_message: message})
    end
  end

  # Pausing stops queues from starting new jobs but lets executing ones run to
  # completion; resuming in `after` covers apply failures. Preserves previously paused
  # queues so running reconcile does not accidentally unpause user-paused queues.
  defp with_paused_queues(fun) do
    queues = QueueDiagnostics.queue_names()

    # Record which queues were active (unpaused) before we pause them
    active_queues =
      Enum.filter(queues, fn q ->
        info = Oban.check_queue(queue: q) || %{}
        not Map.get(info, :paused, false)
      end)

    Enum.each(queues, &Oban.pause_queue(queue: &1))

    try do
      fun.()
    after
      Enum.each(active_queues, &Oban.resume_queue(queue: &1))
    end
  end

  defp wait_for_other_running_jobs(job) do
    timeout_ms = Application.get_env(:pinchflat, :reconcile_wait_timeout_ms) || 1_800_000
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_other_running_jobs(job, timeout_ms, deadline, nil)
  end

  defp do_wait_for_other_running_jobs(job, timeout_ms, deadline, previous_worker_names) do
    case executing_other_job_workers(job.id) do
      [] ->
        :ok

      workers ->
        remaining = deadline - System.monotonic_time(:millisecond)
        worker_names = format_worker_names(workers)

        if remaining <= 0 do
          {:wait_timeout,
           "Apply waited #{format_wait_duration(timeout_ms)} for #{worker_names} to finish and stopped before moving any files. Apply again when they are done."}
        else
          if worker_names != previous_worker_names, do: record_apply_stage(job, "waiting", worker_names)
          Logger.info("Reconcile is waiting for running jobs to finish before moving files (#{worker_names})")
          poll_interval = Application.get_env(:pinchflat, :db_maintenance_poll_interval) || 15_000
          Process.sleep(min(poll_interval, remaining))
          do_wait_for_other_running_jobs(job, timeout_ms, deadline, worker_names)
        end
    end
  end

  defp record_apply_stage(job, stage, blockers \\ nil)
  defp record_apply_stage(%Oban.Job{id: nil}, _stage, _blockers), do: :ok

  defp record_apply_stage(job, stage, blockers) do
    meta = Map.merge(job.meta, %{"reconcile_stage" => stage, "reconcile_blockers" => blockers})
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [meta: meta])
  end

  defp format_wait_duration(timeout_ms) when timeout_ms >= 60_000 do
    minutes = div(timeout_ms, 60_000)
    if minutes == 1, do: "1 minute", else: "#{minutes} minutes"
  end

  defp format_wait_duration(timeout_ms) when timeout_ms >= 1_000 do
    seconds = div(timeout_ms, 1_000)
    if seconds == 1, do: "1 second", else: "#{seconds} seconds"
  end

  defp format_wait_duration(timeout_ms), do: "#{timeout_ms} ms"

  # The job ID is nil when run via `Oban.Testing.perform_job/2`
  defp executing_other_job_workers(job_id) do
    from(j in Oban.Job, where: j.state == "executing", select: j.worker, distinct: true, order_by: [asc: j.worker])
    |> then(fn query -> if job_id, do: where(query, [j], j.id != ^job_id), else: query end)
    |> Repo.all()
  end

  defp format_worker_names(workers) do
    workers
    |> Enum.map(fn worker -> worker |> String.split(".") |> List.last() end)
    |> Enum.uniq()
    |> Enum.join(", ")
  end
end
