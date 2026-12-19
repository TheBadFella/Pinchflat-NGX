defmodule Pinchflat.Downloading.DownloadingHelpers do
  @moduledoc """
  Methods for helping download media

  Many of these methods are made to be kickoff or be consumed by workers.
  """

  require Logger

  use Pinchflat.Media.MediaQuery

  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.Tasks
  alias Pinchflat.Tasks.Task
  alias Pinchflat.Sources.Source
  alias Pinchflat.Sources.AvailabilityPolicy
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Downloading.MediaDownloadWorker

  # Mirrors MediaDownloadWorker's `unique` states. A job in any of these states
  # blocks a new kickoff, so the automatic pass can skip it before trying.
  @active_download_job_states [:available, :scheduled, :retryable, :executing, :suspended]

  @doc """
  Starts tasks for downloading media for any of a sources _pending_ media items.
  Jobs are not enqueued if the source is set to not download media.

  Pending media items are eligible rows, not necessarily live queued jobs, so
  the returned count describes this attempt only: it is the number of download
  jobs newly scheduled by this call. Items that already had an active job are
  skipped before kickoff and reported in the log as `already_queued`, the same
  way a duplicate found by the kickoff transaction is; items that could not be
  queued are reported as `failed`. Neither is counted here.

  The per-item kickoff remains the final uniqueness check, so an item that gains
  an active job between the lookup and its kickoff is still reported as
  `already_queued` rather than `failed`.

  NOTE: this starts a download for each media item that is pending,
  not just the ones that were indexed in this job run. This should ensure
  that any stragglers are caught if, for some reason, they weren't enqueued
  or somehow got de-queued.

  Returns integer() - the count of download jobs newly scheduled by this call.
  """
  def enqueue_pending_download_tasks(source, job_opts \\ [])

  def enqueue_pending_download_tasks(%Source{download_media: true} = source, job_opts) do
    media_items = Media.list_pending_media_items_for_enqueue(source)
    active_ids = active_download_job_media_item_ids(source, media_items)

    counts =
      Enum.reduce(media_items, %{enqueued: 0, already_queued: 0, failed: 0}, fn media_item, counts ->
        outcome =
          if MapSet.member?(active_ids, media_item.id) do
            :already_queued
          else
            case MediaDownloadWorker.kickoff_with_task(media_item, %{}, job_opts) do
              {:ok, _task} -> :enqueued
              {:error, :duplicate_job} -> :already_queued
              {:error, _reason} -> :failed
            end
          end

        Map.update!(counts, outcome, &(&1 + 1))
      end)

    pending_count = counts.enqueued + counts.already_queued + counts.failed

    Logger.info(
      "pending_download_enqueue source_id=#{source.id} pending_count=#{pending_count} " <>
        "enqueued=#{counts.enqueued} already_queued=#{counts.already_queued} failed=#{counts.failed} " <>
        "job_opts_present=#{job_opts != []}"
    )

    counts.enqueued
  end

  def enqueue_pending_download_tasks(%Source{download_media: false} = source, _job_opts) do
    Logger.info("pending_download_enqueue_skipped source_id=#{source.id} reason=source_downloads_disabled")
    0
  end

  defp active_download_job_media_item_ids(_source, []), do: MapSet.new()

  # Filters by source rather than by the pending IDs so a large source doesn't
  # exceed SQLite's bound-parameter limit. Extra IDs from non-pending items are
  # harmless because the result is only used for membership checks.
  defp active_download_job_media_item_ids(%Source{} = source, _media_items) do
    stringified_states = Enum.map(@active_download_job_states, &to_string/1)

    state_filter =
      if Pinchflat.Database.postgres?() do
        dynamic([_t, j, _mi], fragment("?::text", j.state) in ^stringified_states)
      else
        dynamic([_t, j, _mi], fragment("CAST(? AS text)", j.state) in ^stringified_states)
      end

    from(t in Task,
      join: j in assoc(t, :job),
      join: mi in assoc(t, :media_item),
      where: mi.source_id == ^source.id,
      where: fragment("? LIKE ?", j.worker, ^"%.MediaDownloadWorker"),
      where: ^state_filter,
      distinct: true,
      select: t.media_item_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  Reconciles queued download work after a source availability policy changes.

  Policy blocks use `download_prevented_reason: :policy`, so manually or
  error-prevented items are never re-enabled by this operation.

  Returns integer() | :ok.
  """
  def reconcile_availability_policy(%Source{} = source) do
    source
    |> list_media_items_for_policy()
    |> Enum.each(fn media_item ->
      Media.reconcile_availability_policy(source, media_item)
    end)

    if source.enabled && source.download_media do
      enqueue_pending_download_tasks(source)
    else
      dequeue_pending_download_tasks(source)
    end
  end

  @doc """
  Starts retry-style download tasks for any pending media items in a source.
  Existing `last_error` values are cleared when the new attempt begins.

  Returns [{:ok, %Task{}} | {:error, any()}] | :downloads_disabled
  """
  def retry_pending_download_tasks(%Source{download_media: true} = source) do
    source
    |> Media.list_pending_media_items_for()
    |> Enum.map(&MediaDownloadWorker.kickoff_with_task(&1, %{"reset_last_error" => true}))
  end

  def retry_pending_download_tasks(%Source{download_media: false}), do: :downloads_disabled

  @doc """
  Re-enqueues download jobs for retryable media items that have a recorded error.
  Permanent failures are left for an explicit force retry. Pass a source to limit
  the retry to that source; omit it to retry every failed item.

  Returns [{:ok, %Task{}} | {:error, any()}]
  """
  def retry_failed_download_tasks(%Source{} = source) do
    source
    |> Media.list_failed_media_items_for()
    |> do_retry_failed_download_tasks()
  end

  def retry_failed_download_tasks do
    Media.list_failed_media_items()
    |> do_retry_failed_download_tasks()
  end

  defp do_retry_failed_download_tasks(media_items) do
    retryable_media_items = Enum.reject(media_items, &(&1.error_type == :permanent))

    Enum.map(retryable_media_items, &MediaDownloadWorker.kickoff_with_task(&1, %{"reset_last_error" => true}))
  end

  @doc """
  Re-enqueues download jobs for media items that were marked as permanent
  failures (`error_type: :permanent`) and are download-prevented. These items
  are deliberately skipped by `retry_failed_download_tasks/1`, so this is the
  explicit override that re-attempts them. Pass a source to limit the retry to
  that source; omit it to retry every permanently failed item.

  The jobs are enqueued with `force: true` so the worker ignores the persisted
  prevention, and with `reset_last_error: true` so the new attempt starts clean.

  Returns [{:ok, %Task{}} | {:error, any()}]
  """
  def force_retry_permanent_download_tasks(source \\ nil)

  def force_retry_permanent_download_tasks(%Source{} = source) do
    MediaQuery.new()
    |> where(^dynamic(^MediaQuery.for_source(source) and ^MediaQuery.permanent_failure()))
    |> Repo.all()
    |> do_force_retry_permanent_download_tasks()
  end

  def force_retry_permanent_download_tasks(nil) do
    MediaQuery.new()
    |> where(^dynamic(^MediaQuery.permanent_failure()))
    |> Repo.all()
    |> do_force_retry_permanent_download_tasks()
  end

  defp do_force_retry_permanent_download_tasks(media_items) do
    Enum.map(
      media_items,
      &MediaDownloadWorker.kickoff_with_task(&1, %{"force" => true, "reset_last_error" => true})
    )
  end

  @doc """
  Deletes queued download tasks for a source, including replacement downloads
  for media that already has a file. Other worker types are preserved.

  Options:
    - `:include_executing` - when true, also cancels currently executing download tasks

  Returns the number of media items whose download tasks were removed.
  """
  def dequeue_pending_download_tasks(%Source{} = source, opts \\ []) do
    include_executing = Keyword.get(opts, :include_executing, false)

    states =
      if include_executing, do: ~w(available scheduled retryable executing), else: ~w(available scheduled retryable)

    tasks =
      from(t in Task,
        join: job in assoc(t, :job),
        join: media in assoc(t, :media_item),
        where: media.source_id == ^source.id,
        where: job.worker == "Pinchflat.Downloading.MediaDownloadWorker",
        where: job.state in ^states
      )
      |> Repo.all()

    Enum.each(tasks, &Tasks.delete_task/1)
    tasks |> Enum.map(& &1.media_item_id) |> Enum.uniq() |> length()
  end

  @doc """
  Takes a single media item and enqueues a download job if the media should be
  downloaded, based on the source's download settings and whether media is
  considered pending.

  Returns {:ok, %Task{}} | {:error, :should_not_download} | {:error, any()}
  """
  def kickoff_download_if_pending(%MediaItem{} = media_item, job_opts \\ []) do
    media_item = Repo.preload(media_item, :source)

    case AvailabilityPolicy.evaluate(media_item.source, media_item.availability) do
      {:block, reason} ->
        Logger.info("download_enqueue_skipped media_item_id=#{media_item.id} reason=availability_policy_#{reason}")

        {:error, :should_not_download}

      :allow ->
        if media_item.source.download_media && Media.pending_download?(media_item) do
          Logger.info("Kicking off download for media item ##{media_item.id} (#{media_item.media_id})")

          MediaDownloadWorker.kickoff_with_task(media_item, %{}, job_opts)
        else
          reason = if media_item.source.download_media, do: "media_not_pending", else: "source_downloads_disabled"
          Logger.info("download_enqueue_skipped media_item_id=#{media_item.id} reason=#{reason}")
          {:error, :should_not_download}
        end
    end
  end

  defp list_media_items_for_policy(source) do
    MediaQuery.new()
    |> where(^MediaQuery.for_source(source))
    |> Repo.all()
  end

  @doc """
  For a given source, enqueues download jobs for all media items _that have already been downloaded_.

  This is useful for when a source's download settings have changed and you want to run through all
  existing media and retry the download. For instance, if the source didn't originally download thumbnails
  and you've changed the source to download them, you can use this to download all the thumbnails for
  existing media items.

  NOTE: enqueues each downloaded item with `force: true`, which passes `:force_overwrites` to yt-dlp and
  replaces the existing media file. For Media Watch items, a fresh remote check runs first; if the item is
  held or cannot be verified, the job records the reason instead of silently skipping.

  NOTE: unrelated to the MediaQualityUpgradeWorker, which is for redownloading media items for quality upgrades
  or improved sponsorblock segments

  Returns [{:ok, %Task{}} | {:error, any()}]
  """
  def kickoff_redownload_for_existing_media(%Source{} = source) do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(
      ^dynamic(
        [m, s, mp],
        ^MediaQuery.for_source(source) and
          ^MediaQuery.downloaded() and
          not (^MediaQuery.download_prevented())
      )
    )
    |> Repo.all()
    # `force: true` is required because these media items have already been downloaded.
    # Without it the worker's pending-download check fails and the job no-ops.
    |> Enum.map(&MediaDownloadWorker.kickoff_with_task(&1, %{force: true}))
  end
end
