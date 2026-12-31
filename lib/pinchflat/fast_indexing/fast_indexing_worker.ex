defmodule Pinchflat.FastIndexing.FastIndexingWorker do
  @moduledoc false

  use Oban.Worker,
    queue: :fast_indexing,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable, :executing, :suspended]],
    tags: ["media_source", "fast_indexing", "show_in_dashboard"]

  require Logger

  alias __MODULE__
  alias Pinchflat.Repo
  alias Pinchflat.Tasks
  alias Pinchflat.Media
  alias Pinchflat.Sources
  alias Pinchflat.Settings
  alias Pinchflat.Sources.Source
  alias Pinchflat.FastIndexing.FastIndexingHelpers
  alias Pinchflat.Lifecycle.Notifications.SourceNotifications

  @doc """
  Starts the source fast indexing worker and creates a task for the source.

  Returns {:ok, %Task{}} | {:error, :duplicate_job} | {:error, %Ecto.Changeset{}}
  """
  def kickoff_with_task(source, opts \\ []) do
    %{id: source.id}
    |> FastIndexingWorker.new(opts)
    |> Tasks.create_job_with_task(source)
  end

  @doc """
  Similar to `MediaCollectionIndexingWorker`, but for working with RSS feeds.
  `MediaCollectionIndexingWorker` should be preferred in general, but this is
  useful for downloading small batches of media items via fast indexing.

  Only kicks off downloads for media that _should_ be downloaded
  (ie: the source is set to download and the media matches the profile's format preferences)

  Order of operations:
    1. FastIndexingWorker (this module) periodically checks the YouTube RSS feed for new media.
       with `FastIndexingHelpers.index_and_kickoff_downloads`
    2. If the above `index_and_kickoff_downloads` finds new media items in the RSS feed,
       it indexes them with a yt-dlp call to create the media item records then kicks off downloading
       tasks (MediaDownloadWorker) for any new media items _that should be downloaded_.
    3. Once downloads are kicked off, this worker sends a notification to the apprise server if applicable
       then reschedules itself to run again in the future.

  Returns :ok | {:ok, :job_exists} | {:ok, %Task{}}
  """
  @impl Oban.Worker
  def perform(%Oban.Job{meta: meta, args: %{"id" => source_id}}) do
    source = Sources.get_source!(source_id)

    if source.fast_index and not Source.archived?(source) do
      pending = Map.get(meta || %{}, "upcoming_checks", %{})
      next_checks = perform_indexing_and_send_notification(source, pending)
      enqueue_next_index(source, next_checks)
    else
      :ok
    end
  rescue
    Ecto.NoResultsError -> Logger.info("#{__MODULE__} discarded: source #{source_id} not found")
    Ecto.StaleEntryError -> Logger.info("#{__MODULE__} discarded: source #{source_id} stale")
  end

  defp perform_indexing_and_send_notification(source, pending) do
    apprise_server = Settings.get!(:apprise_server)

    {items, next_checks} = FastIndexingHelpers.index_and_kickoff_downloads(source, pending)
    new_media_items = Enum.filter(items, &Media.pending_download?(&1))

    if source.download_media do
      SourceNotifications.send_new_media_notification(apprise_server, source, length(new_media_items), new_media_items)
    end

    next_checks
  end

  # Scheduling options are independent of the per-video deadlines.
  defp reschedule_indexing(source) do
    # Reload so a frequency saved during this run applies to the next one
    next_run_in = Repo.reload!(source).fast_index_frequency_minutes * 60

    # The worker dedupes new jobs against the `:incomplete` states, which include
    # `:executing`, to prevent concurrent indexing of the same source. This reschedule,
    # however, runs from _inside_ the executing job, so deduping against `:executing`
    # would treat the still-running job as a duplicate of its own successor and silently
    # skip rescheduling. Override the insert to dedupe against pending states only so the
    # next run is always enqueued (while still preventing duplicate pending jobs).
    unique_opts = [period: :infinity, states: [:available, :scheduled, :retryable]]

    [schedule_in: next_run_in, unique: unique_opts]
  end

  defp enqueue_next_index(source, next_checks) do
    # Metadata survives restarts without changing the source job's unique args.
    opts = Keyword.put(reschedule_indexing(source), :meta, %{"upcoming_checks" => next_checks})

    case kickoff_with_task(source, opts) do
      {:ok, task} -> {:ok, task}
      {:error, :duplicate_job} -> {:ok, :job_exists}
    end
  end
end
