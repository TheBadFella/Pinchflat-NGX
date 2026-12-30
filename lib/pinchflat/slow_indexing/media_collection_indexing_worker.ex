defmodule Pinchflat.SlowIndexing.MediaCollectionIndexingWorker do
  @moduledoc false

  use Oban.Worker,
    queue: :media_collection_indexing,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable, :executing, :suspended]],
    tags: ["media_source", "media_collection_indexing", "show_in_dashboard"]

  require Logger

  alias __MODULE__
  alias Pinchflat.Tasks
  alias Pinchflat.Sources
  alias Pinchflat.Settings
  alias Pinchflat.Sources.Source
  alias Pinchflat.FastIndexing.FastIndexingWorker
  alias Pinchflat.SlowIndexing.SlowIndexingHelpers
  alias Pinchflat.Lifecycle.Notifications.SourceNotifications

  @doc """
  Starts the source slow indexing worker and creates a task for the source.

  Returns {:ok, %Task{}} | {:error, :duplicate_job} | {:error, %Ecto.Changeset{}}
  """
  def kickoff_with_task(source, job_args \\ %{}, job_opts \\ []) do
    %{id: source.id}
    |> Map.merge(job_args)
    |> MediaCollectionIndexingWorker.new(job_opts)
    |> Tasks.create_job_with_task(source)
  end

  @doc """
  The ID is that of a source _record_, not a YouTube channel/playlist ID. Indexes
  the provided source, kicks off downloads for each new MediaItem, and
  reschedules the job to run again in the future. It will ALWAYS index a source
  if it's never been indexed before or if `force` is set to `true`, but rescheduling
  is determined by the `index_frequency_minutes` field.

  README: Re-scheduling here works a little different than you may expect.
  The reschedule time is relative to the time the job has actually _completed_.
  This has some benefits but also side effects to be aware of:

  - Benefit: No chance for jobs to overlap if a job takes longer than the
    scheduled interval. Less likely to hit API rate limits.
  - Side effect: Intervals are "soft" and _always_ walk forward. This may cause
    user confusion since a 30-minute job scheduled for every hour will
    actually run every 1 hour and 30 minutes. The tradeoff of not inundating
    the API with requests and also not overlapping jobs is worth it, IMO.

  Order of operations:
    1. The user saves a source
    2. This job is automatically scheduled immediately. This happens in all cases.
    3. This job indexes all content for the given source. A download job is
       enqueued for each media item that should be downloaded. This can be impacted
       by the `download_media` field on the source as well as the profile's
       shorts/livestream behaviour. At this step we also attach a file reader
       to the `yt-dlp` output file so we can create media items as they come in
       for a little speedup (see {Fast,Slow}IndexingHelpers comments for more)
    4. If this job is meant to reschedule (ie: has an index frequency > 0),
       it reschedules itself. If not, it runs once and does not reschedule
    5. If the source uses fast indexing, that job is kicked off as well. It
       uses RSS to run a smaller, faster, and more frequent index. That job
       handles rescheduling itself but largely has a similar behaviour to this
       job in that it runs and index and maybe kicks off media download jobs.
       Check out `FastIndexingWorker` comments for more.
    6. If the job reschedules, the cycle from step 3 repeats until the heat death
       of the universe. The user changing things like the index frequency can
       dequeue or reschedule jobs as well

  NOTE: Since indexing can take a LONG time, I should check what happens if an
  application restart occurs while a job is running. Will the job be lost?

  Returns :ok | {:ok, %Task{}} | {:error, reason}
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => source_id} = args, id: job_id}) do
    source = Sources.get_source!(source_id)
    if Source.archived?(source), do: {:cancel, :archived_source}, else: index_source(source, args, job_id)
  rescue
    Ecto.NoResultsError -> Logger.info("#{__MODULE__} discarded: source #{source_id} not found")
    Ecto.StaleEntryError -> Logger.info("#{__MODULE__} discarded: source #{source_id} stale")
  end

  defp index_source(source, args, job_id) do
    indexing_opts = [was_forced: args["force"], progress: fn status -> update_progress(job_id, status) end]

    case {source.index_frequency_minutes, source.last_indexed_at} do
      {index_freq, _} when index_freq > 0 ->
        # If the indexing is on a schedule simply run indexing and reschedule
        with result when is_list(result) <- perform_indexing_and_notification(source, indexing_opts) do
          maybe_enqueue_fast_indexing_task(source)
          reschedule_indexing(source)
        end

      {_, nil} ->
        # If the source has never been indexed, index it once
        # even if it's not meant to reschedule
        with result when is_list(result) <- perform_indexing_and_notification(source, indexing_opts) do
          :ok
        end

      _ ->
        # If the source HAS been indexed and is not meant to reschedule,
        # perform a no-op (unless forced)
        if args["force"] do
          with result when is_list(result) <- perform_indexing_and_notification(source, indexing_opts) do
            :ok
          end
        else
          :ok
        end
    end
  end

  defp update_progress(nil, _status), do: :ok

  defp update_progress(job_id, status) do
    if task = Tasks.get_task_by_job_id(job_id) do
      Tasks.update_task_progress(task, %{progress_status: status})
    end
  rescue
    Ecto.StaleEntryError -> :ok
  end

  defp perform_indexing_and_notification(source, indexing_opts) do
    apprise_server = Settings.get!(:apprise_server)

    SourceNotifications.wrap_new_media_notification(apprise_server, source, fn ->
      SlowIndexingHelpers.index_and_enqueue_download_for_media_items(source, indexing_opts)
    end)
    |> case do
      # The source was turned off; finish without rescheduling.
      :source_removed -> {:ok, :source_removed}
      result -> result
    end
  end

  defp reschedule_indexing(source) do
    next_run_in = source.index_frequency_minutes * 60

    %{id: source.id}
    |> MediaCollectionIndexingWorker.new(schedule_in: next_run_in, unique: reschedule_unique_opts())
    |> Tasks.create_job_with_task(source)
    |> case do
      {:ok, task} -> {:ok, task}
      {:error, :duplicate_job} -> {:ok, :job_exists}
    end
  end

  # The worker dedupes new jobs against the `:incomplete` states, which include
  # `:executing`, to prevent concurrent indexing of the same source. This reschedule,
  # however, runs from _inside_ the executing job, so deduping against `:executing`
  # would treat the still-running job as a duplicate of its own successor and silently
  # skip rescheduling. Override the insert to dedupe against pending states only so the
  # next run is always enqueued (while still preventing duplicate pending jobs).
  defp reschedule_unique_opts do
    [period: :infinity, states: [:available, :scheduled, :retryable]]
  end

  defp maybe_enqueue_fast_indexing_task(source) do
    if source.fast_index do
      Tasks.delete_pending_tasks_for(source, "FastIndexingWorker")

      next_run_in = source.fast_index_frequency_minutes * 60

      %{id: source.id}
      |> FastIndexingWorker.new(schedule_in: next_run_in)
      |> Tasks.create_job_with_task(source)
    end
  end
end
