defmodule Pinchflat.Downloading.MediaDownloadWorker do
  @moduledoc false

  use Oban.Worker,
    queue: :media_fetching,
    priority: 5,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable, :executing, :suspended]],
    tags: ["media_item", "media_fetching", "show_in_dashboard"]

  require Logger
  import Ecto.Query, only: [from: 2]

  alias __MODULE__
  alias Pinchflat.Tasks
  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.Settings
  alias Pinchflat.Sources.Source
  alias Pinchflat.Sources.PlaylistFiles
  alias Pinchflat.Media.FileSyncing
  alias Pinchflat.Media.DownloadState
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.YtDlp.TransientMedia
  alias Pinchflat.YtDlp.UnavailableMedia
  alias Pinchflat.Downloading.DownloadError
  alias Pinchflat.Downloading.FirstArtifact
  alias Pinchflat.Downloading.MediaDownloader
  alias Pinchflat.Downloading.ReplacementGuard
  alias Pinchflat.Downloading.SpaceProtection

  alias Pinchflat.Lifecycle.UserScripts.CommandRunner, as: UserScriptRunner
  alias Pinchflat.MediaServers
  alias Pinchflat.MediaWatch

  # A stream that has ended but is still being processed by YouTube is rechecked
  # on this interval, up to the give-up limit below.
  @post_live_recheck_seconds 30 * 60
  @post_live_give_up_hours 72
  @post_live_terminal_error "This stream ended but YouTube was still processing the recording after 72 hours. Retry the download later."

  @recent_priority 1
  @backfill_priority 5

  # RSS can contain months-old uploads during a new subscription. Use the
  # publication time for both discovery paths, leaving explicit options intact.
  def kickoff_automatic(item, opts) do
    opts = Keyword.put_new_lazy(opts, :priority, fn -> automatic_priority(item.uploaded_at, DateTime.utc_now()) end)
    kickoff_with_task(item, %{}, opts)
  end

  @doc false
  def automatic_priority(%DateTime{} = uploaded_at, now) do
    if DateTime.diff(now, uploaded_at, :second) in 0..86_399, do: @recent_priority, else: @backfill_priority
  end

  def automatic_priority(nil, _now), do: @backfill_priority

  # When new arrivals are continuous, let one overdue first attempt go
  # next. Priority zero cannot trigger another promotion. Recheck eligibility
  # in the update so another worker claiming the job wins the race.
  @doc false
  def advance_backfill(%Oban.Job{priority: @recent_priority, attempt: 1, meta: meta} = job)
      when not is_map_key(meta, "advanced_backfill") do
    # Oban gives a snoozed job its attempt back, so remember that this one had its turn.
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [meta: Map.put(meta, "advanced_backfill", true)])
    cutoff = DateTime.add(DateTime.utc_now(), -3600, :second)

    waiting =
      from j in Oban.Job,
        where: j.queue == "media_fetching" and j.worker == ^inspect(__MODULE__),
        where: j.state == "available" and j.attempt == 0 and j.priority == @backfill_priority,
        where: j.scheduled_at <= ^cutoff,
        where: is_nil(j.args["force"]) and is_nil(j.args["reset_last_error"]) and is_nil(j.args["quality_upgrade?"])

    oldest = from j in waiting, order_by: [asc: j.scheduled_at, asc: j.id], limit: 1, select: j.id
    Repo.update_all(from(j in waiting, where: j.id in subquery(oldest)), set: [priority: 0])
  end

  def advance_backfill(_job), do: :ok

  @doc """
  Starts the media_item media download worker and creates a task for the media_item.

  Returns {:ok, %Task{}} | {:error, :duplicate_job} | {:error, %Ecto.Changeset{}}
  """
  def kickoff_with_task(media_item, job_args \\ %{}, job_opts \\ []) do
    case Repo.transaction(fn ->
           maybe_replace_existing_manual_retry(media_item, job_args)

           result =
             %{id: media_item.id}
             |> Map.merge(job_args)
             |> MediaDownloadWorker.new(job_opts)
             |> Tasks.create_job_with_task(media_item)

           case result do
             {:ok, task} -> {:created, task}
             {:error, :duplicate_job} -> {:duplicate, nil}
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, {:created, task}} -> {:ok, task}
      {:ok, {:duplicate, _}} -> {:error, :duplicate_job}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  For a given media item, download the media alongside any options.
  Does not download media if its source is set to not download media
  (unless forced).

  Options:
    - `force`: force download even if the source is set to not download media. Fully
      re-downloads media, including the video
    - `quality_upgrade?`: re-downloads media, including the video. Does not force download
      if the source is set to not download media

  Returns :ok | {:error, any, ...any}
  """
  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id, args: %{"id" => media_item_id} = args} = job) do
    case SpaceProtection.preflight(job_id) do
      :ok ->
        advance_backfill(job)
        should_force = Map.get(args, "force", false)
        is_quality_upgrade = Map.get(args, "quality_upgrade?", false)
        should_reset_last_error = Map.get(args, "reset_last_error", false)

        current = media_item_id |> Media.get_media_item!() |> Repo.preload(:source)

        cond do
          Source.archived?(current.source) ->
            {:cancel, :archived_source}

          missing_watched_active_file?(current) ->
            restore_missing_active_file(current, job_id)

          not is_nil(current.watch_enrollment_pending_at) or
              (not is_nil(current.watch_download_started_at) and current.watch_postprocessing_pending) ->
            if current.watch_postprocessing_pending do
              finish_first_download_postprocessing(current, current, false)
            else
              finish_pending_download(current)
            end

          current.watch_download_started_at && is_nil(current.media_downloaded_at) && FirstArtifact.pending?(current) ->
            resume_first_artifact(current)

          true ->
            media_item = fetch_and_run_prevent_download_user_script(media_item_id)
            maybe_reset_last_error(media_item, should_reset_last_error)

            case should_download_media(media_item, should_force, is_quality_upgrade) do
              :ok ->
                case MediaWatch.ensure_replacement_ready(media_item.id) do
                  :ok ->
                    download_media_and_schedule_jobs(
                      media_item,
                      is_quality_upgrade,
                      should_force,
                      should_reset_last_error,
                      job
                    )

                  {:blocked, message} ->
                    {:ok, _} =
                      Media.update_media_item(Repo.reload!(media_item), %{
                        last_error: message,
                        error_type: :transient
                      })

                    maybe_update_progress(job_id, %{progress_status: message})
                    Logger.warning("watched replacement blocked for media item ##{media_item.id}: #{message}")
                    {:ok, :non_retry}
                end

              {:skip, reason} ->
                Logger.info(
                  "media_download_skipped media_item_id=#{media_item.id} source_id=#{media_item.source_id} reason=#{reason}"
                )

                :ok
            end
        end

      {:snooze, seconds} ->
        {:snooze, seconds}
    end
  rescue
    Ecto.NoResultsError ->
      Logger.info("#{__MODULE__} discarded: media item #{media_item_id} not found")

    Ecto.StaleEntryError ->
      Logger.info("#{__MODULE__} discarded: media item #{media_item_id} stale")

    error in [Exqlite.Error, Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("media download state unavailable for item ##{media_item_id}: #{inspect(error)}")
      {:error, :download_state_unavailable}
  end

  # A watched item whose active file vanished still has a verified original
  # archive, so it can be repaired without a yt-dlp run. Only a genuinely
  # missing file triggers this; a present-but-different active file is a user
  # edit and is left alone.
  defp missing_watched_active_file?(%MediaItem{} = item) do
    watch = MediaWatch.get_watch_for_media_item(item.id)

    is_binary(item.media_filepath) and not is_nil(watch) and watch.archive_state == "published" and
      is_nil(watch.released_at) and not File.regular?(item.media_filepath)
  end

  defp restore_missing_active_file(%MediaItem{} = item, job_id) do
    Logger.info("restoring missing active media for watched item ##{item.id} from its verified archive")

    case MediaWatch.restore_active_from_archive(item) do
      {:ok, restored} ->
        maybe_update_progress(job_id, %{progress_status: "Restored active media from verified original archive"})

        {:ok, _} = Media.update_media_item(Repo.reload(restored), %{last_error: nil, error_type: nil})
        :ok

      {:error, reason} ->
        Logger.warning("active media restoration unavailable for item ##{item.id}: #{inspect(reason)}")
        {:error, :active_media_restore_failed}
    end
  end

  # Recheck retention here because media may have expired while its upgrade was queued.
  # Forced downloads retain their explicit override of automatic download restrictions.
  defp should_download_media(media_item, should_force, true = _is_quality_upgrade) do
    cond do
      should_force -> :ok
      !media_item.source.download_media -> {:skip, :source_downloads_disabled}
      media_item.prevent_download -> {:skip, :item_prevented}
      Media.retention_cullable?(media_item) -> {:skip, :retention_expired}
      true -> :ok
    end
  end

  # If it's not a quality upgrade, additionally check if the media item is pending download
  defp should_download_media(media_item, should_force, _is_quality_upgrade) do
    source = media_item.source
    is_pending = Media.pending_download?(media_item)

    cond do
      should_force -> :ok
      !source.download_media -> {:skip, :source_downloads_disabled}
      media_item.prevent_download -> {:skip, :item_prevented}
      is_pending -> :ok
      media_item.watch_download_started_at && is_nil(media_item.media_downloaded_at) -> :ok
      true -> {:skip, skip_reason_for_not_pending(media_item)}
    end
  end

  # If a user script exists and, when run, returns a non-zero exit code, prevent this and all future downloads
  # of the media item.
  defp fetch_and_run_prevent_download_user_script(media_item_id) do
    media_item = Media.get_media_item!(media_item_id)

    {:ok, media_item} =
      case run_user_script(:media_pre_download, media_item) do
        {:ok, _, exit_code} when exit_code != 0 ->
          Media.update_download_state(media_item, {:manual, true})

        _ ->
          {:ok, media_item}
      end

    Repo.preload(media_item, source: :media_profile)
  end

  defp download_media_and_schedule_jobs(
         media_item,
         is_quality_upgrade,
         should_force,
         should_reset_last_error,
         %Oban.Job{id: job_id} = job
       ) do
    overwrite_behaviour = if should_force || is_quality_upgrade, do: :force_overwrites, else: :no_force_overwrites

    override_opts = [
      job_id: job_id,
      overwrite_behaviour: overwrite_behaviour,
      replacement: if(is_quality_upgrade and not should_force, do: :automatic),
      progress_handler: build_progress_handler(job_id, reset_last_error?: should_reset_last_error),
      skip_download_precheck: should_skip_download_precheck?(media_item)
    ]

    # This marker is created only for a previously undownloaded item. A partial
    # metadata write can add a filepath, but cannot make its retry an old library.
    media_item =
      if is_nil(media_item.media_downloaded_at) and is_nil(media_item.media_filepath) and
           is_nil(media_item.watch_download_started_at) do
        {:ok, started} =
          Media.update_media_item(media_item, %{
            watch_download_started_at: DateTime.utc_now() |> DateTime.truncate(:second)
          })

        started
      else
        media_item
      end

    case MediaDownloader.download_for_media_item(media_item, override_opts) do
      {:ok, downloaded_media_item} ->
        maybe_update_progress(job_id, %{progress_percent: 100.0, progress_status: "Finishing"})

        finish_first_download_postprocessing(media_item, downloaded_media_item, is_quality_upgrade, should_force)

      {:recovered, recovered_media_item, _message} ->
        persist_download_failure(recovered_media_item, :transient, should_force)
        {:error, :retry}

      {:error, :upcoming, message} ->
        defer_stream(job_id, TransientMedia.upcoming_delay(message) || @post_live_recheck_seconds)

      {:error, :active_stream, timestamp} ->
        handle_active_stream(media_item, job_id, should_force, timestamp)

      {:error, :unsuitable_for_download, _message} ->
        persist_download_failure(media_item, :transient, should_force)
        {:ok, :non_retry}

      {:error, :post_live_processing, message} ->
        handle_post_live_processing(media_item, job, message, should_force)

      {:error, :staging_unavailable, message} ->
        persist_download_failure(media_item, :transient, should_force)
        maybe_update_progress(job_id, %{progress_status: message})
        {:ok, :non_retry}

      {:error, :watch_hold, message} ->
        persist_download_failure(media_item, :transient, should_force)
        maybe_update_progress(job_id, %{progress_status: message})
        Logger.warning("watched replacement held for media item ##{media_item.id}: #{message}")
        {:ok, :non_retry}

      {:error, :replacement_discarded, message} ->
        maybe_update_progress(job_id, %{progress_percent: 100.0, progress_status: message})
        ReplacementGuard.record_discard(media_item, message)

      {:error, :codec_plugin_unavailable, message} ->
        maybe_update_progress(job_id, %{progress_status: message})
        Logger.error("ordered codec plugin unavailable: #{inspect(message)}")
        {:snooze, 60}

      {:error, :cancelled, message} ->
        maybe_update_progress(job_id, %{progress_status: message})
        {:cancel, message}

      {:error, :shared_download_path, message} ->
        maybe_update_progress(job_id, %{progress_status: message})
        {:cancel, :shared_download_path}

      {:error, :migration_hold, _message} ->
        maybe_update_progress(job_id, %{progress_status: "Database migration in progress, retrying later"})
        {:snooze, 30}

      {:error, :insufficient_storage, message} ->
        maybe_update_progress(job_id, %{progress_status: message})
        {:snooze, 60}

      {:error, :artifact_persistence_failed, message} ->
        maybe_update_progress(job_id, %{progress_status: message})
        {:error, :artifact_persistence_failed}

      {:error, :filtered, message} ->
        persist_download_failure(media_item, :permanent, should_force)
        maybe_update_progress(job_id, %{progress_status: "Skipped: does not match download filters"})
        Logger.info("yt-dlp download skipped by filter: #{inspect(message)}")
        {:ok, :non_retry}

      {:error, _error_atom, message} ->
        maybe_ignore_unavailable_media(media_item, job_id, message, should_force)
    end
  end

  # An announcement can predate the broadcast by weeks. Without a start time
  # keep checking rather than permanently blocking a newly live recording.
  defp live_delay(started, now) when is_integer(started) and started > 0 do
    remaining = started + @post_live_give_up_hours * 3600 - now
    remaining |> max(0) |> min(@post_live_recheck_seconds)
  end

  defp live_delay(_, _), do: @post_live_recheck_seconds

  defp handle_active_stream(item, job_id, should_force, timestamp) do
    remaining = live_delay(timestamp, System.system_time(:second))

    if remaining > 0 do
      defer_stream(job_id, min(remaining, @post_live_recheck_seconds))
    else
      current = Repo.reload!(item)

      if is_nil(current.media_downloaded_at) and is_nil(current.media_filepath) do
        attrs = DownloadState.transition(current, {:failure, :permanent, should_force})
        reason = "No recording available after 72 hours. Retry manually when the archive is ready."
        {:ok, _} = Media.update_media_item(current, Map.put(attrs, :last_error, reason))
      end

      {:ok, :non_retry}
    end
  end

  defp defer_stream(job_id, seconds) do
    next_check = DateTime.add(DateTime.utc_now(), seconds, :second, Calendar.UTCOnlyTimeZoneDatabase)

    maybe_update_progress(job_id, %{
      progress_status: "Waiting for broadcast. Next check at #{format_utc_datetime(next_check)} UTC"
    })

    {:snooze, seconds}
  end

  # The broadcast has ended, but yt-dlp reports the recording is still processing.
  # Keep the item pending and recheck, until the give-up limit measured from the
  # publication time (or the job's insert time when that is unknown) is reached.
  # The limit only stops the waiting; it is not a readiness signal.
  defp handle_post_live_processing(media_item, job, message, should_force) do
    if post_live_waiting_expired?(media_item, job) do
      persist_post_live_give_up(media_item, should_force)
      maybe_update_progress(job.id, %{progress_status: @post_live_terminal_error})
      Logger.info("post_live give-up for media item ##{media_item.id}: #{inspect(message)}")
      {:ok, :non_retry}
    else
      next_check = DateTime.utc_now() |> DateTime.add(@post_live_recheck_seconds, :second)

      maybe_update_progress(job.id, %{
        progress_status:
          "Stream ended; YouTube is still processing the recording. Next check at " <>
            format_utc_datetime(next_check) <> " UTC"
      })

      Logger.info("post_live recheck scheduled for media item ##{media_item.id} at #{DateTime.to_iso8601(next_check)}")

      {:snooze, @post_live_recheck_seconds}
    end
  end

  defp post_live_waiting_expired?(media_item, %Oban.Job{inserted_at: inserted_at}) do
    reference = media_item.uploaded_at || inserted_at

    DateTime.diff(DateTime.utc_now(), reference, :hour) >= @post_live_give_up_hours
  end

  # The transient state and the explanation are written together so the item page
  # shows both, and a later index or manual retry can still clear them.
  defp persist_post_live_give_up(media_item, should_force) do
    current = Repo.reload!(media_item)
    attrs = DownloadState.transition(current, {:failure, :transient, should_force})
    {:ok, _} = Media.update_media_item(current, Map.put(attrs, :last_error, @post_live_terminal_error))
    :ok
  end

  defp format_utc_datetime(%DateTime{} = datetime) do
    datetime
    |> DateTime.truncate(:second)
    |> Calendar.strftime("%Y-%m-%d %H:%M")
  end

  defp resume_first_artifact(item) do
    with {:ok, metadata} <- FirstArtifact.resume(item),
         {:ok, recovered} <- MediaDownloader.restore_first_artifact(item, metadata) do
      case finish_first_download_postprocessing(item, recovered, false) do
        :ok ->
          # The failure that left this journal is resolved; don't keep showing it.
          {:ok, _} = Media.update_media_item(Repo.reload(recovered), %{last_error: nil, error_type: nil})
          :ok

        error ->
          error
      end
    else
      {:error, reason} ->
        Logger.error("first artifact recovery failed for media item ##{item.id}: #{inspect(reason)}")
        {:error, :first_artifact_needs_recovery}

      {:error, reason, _message} ->
        Logger.error("first artifact recovery failed for media item ##{item.id}: #{inspect(reason)}")
        {:error, :first_artifact_needs_recovery}
    end
  rescue
    error in [Exqlite.Error, Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("first artifact recovery write failed for item ##{item.id}: #{inspect(error)}")
      {:error, :first_artifact_needs_recovery}
  end

  defp finish_first_download_postprocessing(old_item, downloaded_item, is_quality_upgrade, should_force \\ false) do
    # Only a successful application postprocessing run completes the artifact.
    first? = is_nil(old_item.media_downloaded_at) and downloaded_item.watch_postprocessing_pending
    redownload? = is_quality_upgrade or (should_force and not is_nil(old_item.media_downloaded_at))
    :ok = FileSyncing.delete_outdated_files(old_item, downloaded_item)

    script_result =
      if first? and FirstArtifact.completed_at(downloaded_item) do
        :ok
      else
        run_user_script(:media_downloaded, downloaded_item)
      end

    # The default-off lifecycle script remains advisory. A prospective watched
    # artifact is not complete until its configured script exits successfully.
    if first? and not script_succeeded?(script_result) do
      {:error, :postprocessing_failed}
    else
      complete_download_postprocessing(downloaded_item, redownload?, first?)
    end
  rescue
    error in [Exqlite.Error, Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("media finalization write failed for item ##{downloaded_item.id}: #{inspect(error)}")
      {:error, :finalization_failed}
  end

  defp script_succeeded?(:ok), do: true
  defp script_succeeded?({:ok, :no_executable}), do: true
  defp script_succeeded?({:ok, _, 0}), do: true
  defp script_succeeded?(_), do: false

  defp complete_download_postprocessing(downloaded_item, redownload?, first?) do
    attrs = %{
      media_size_bytes: compute_media_filesize(downloaded_item),
      media_redownloaded_at: get_redownloaded_at(redownload?, downloaded_item.media_redownloaded_at)
    }

    attrs =
      if first? do
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        case FirstArtifact.mark_completed(downloaded_item, now) do
          :ok ->
            attrs
            |> Map.put(:watch_postprocessing_pending, false)
            |> Map.put(:watch_enrollment_pending_at, FirstArtifact.completed_at(downloaded_item) || now)

          {:error, reason} ->
            {:error, reason}
        end
      else
        if is_nil(downloaded_item.media_downloaded_at) and not is_nil(downloaded_item.watch_download_started_at) do
          attrs
          |> Map.put(:media_downloaded_at, DateTime.utc_now() |> DateTime.truncate(:second))
          |> Map.put(:watch_download_started_at, nil)
        else
          attrs
        end
      end

    case attrs do
      {:error, reason} ->
        Logger.error("first artifact completion marker failed for item ##{downloaded_item.id}: #{inspect(reason)}")
        {:error, :finalization_failed}

      attrs ->
        finalize_download_postprocessing(downloaded_item, first?, attrs)
    end
  end

  # Adds the new download to its source's playlist files. A failure is logged
  # by PlaylistFiles and never fails the download.
  defp maybe_sync_playlist_files(media_item) do
    case Repo.preload(media_item, :source).source do
      %Source{collection_type: type, playlist_files: true} = source when type in [:channel, :playlist] ->
        PlaylistFiles.sync(source)

      _source ->
        :ok
    end
  end

  defp finalize_download_postprocessing(downloaded_item, first?, attrs) do
    result =
      if first? do
        Repo.transaction(fn ->
          # Reserve before reading: both SQLite and PostgreSQL must see the
          # current phase rather than applying a stale worker's finalization.
          Repo.update_all(from(item in MediaItem, where: item.id == ^downloaded_item.id),
            set: [updated_at: DateTime.utc_now() |> DateTime.truncate(:second)]
          )

          current = Repo.get!(MediaItem, downloaded_item.id)

          cond do
            not is_nil(current.media_downloaded_at) or not is_nil(current.watch_enrollment_pending_at) ->
              current

            current.watch_postprocessing_pending ->
              case Media.update_media_item(current, attrs) do
                {:ok, updated} -> updated
                {:error, reason} -> Repo.rollback(reason)
              end

            true ->
              Repo.rollback(:first_artifact_state_changed)
          end
        end)
      else
        Media.update_media_item(downloaded_item, attrs)
      end

    case result do
      {:ok, updated} ->
        maybe_sync_playlist_files(updated)

        if first? do
          finish_pending_download(updated)
        else
          MediaServers.dispatch_post_download_refresh(updated)
          :ok
        end

      {:error, reason} ->
        Logger.error("media finalization failed for media item ##{downloaded_item.id}: #{inspect(reason)}")
        {:error, :finalization_failed}
    end
  rescue
    error in [Exqlite.Error, Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("media finalization write failed for item ##{downloaded_item.id}: #{inspect(error)}")
      {:error, :finalization_failed}
  end

  defp finish_pending_download(item) do
    case MediaWatch.complete_pending_download(item) do
      {:ok, completed} ->
        case FirstArtifact.clear(completed) do
          :ok ->
            MediaServers.dispatch_post_download_refresh(completed)
            :ok

          {:error, reason} ->
            Logger.error("first artifact verification failed for media item ##{item.id}: #{inspect(reason)}")
            {:error, :enrollment_failed}
        end

      {:error, reason} ->
        Logger.error("media_watch enrollment failed for media item ##{item.id}: #{inspect(reason)}")
        {:error, :enrollment_failed}
    end
  rescue
    error in [Exqlite.Error, Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("media_watch enrollment write failed for item ##{item.id}: #{inspect(error)}")
      {:error, :enrollment_failed}
  end

  # If the "ignore unavailable media" setting is enabled and the error indicates the
  # media is permanently inaccessible (members-only, private, or removed), keep the
  # existing unavailable metadata while recording the durable permanent state.
  defp maybe_ignore_unavailable_media(media_item, job_id, message, should_force) do
    if Settings.get!(:ignore_unavailable_media) && UnavailableMedia.error?(message) do
      Logger.info("Ignoring unavailable media item ##{media_item.id}: #{inspect(message)}")

      unavailable_attrs = %{
        unavailable_at: DateTime.utc_now(),
        unavailable_reason: UnavailableMedia.matched_reason(message)
      }

      current_media_item = Repo.reload!(media_item)
      state_attrs = DownloadState.transition(current_media_item, {:failure, :permanent, should_force})
      {:ok, _} = Media.update_media_item(current_media_item, Map.merge(state_attrs, unavailable_attrs))

      {:ok, :non_retry}
    else
      action_on_error(media_item, job_id, message, should_force)
    end
  end

  defp build_progress_handler(job_id, opts) do
    initial_status = if Keyword.get(opts, :reset_last_error?, false), do: "Retry requested", else: "Queued"
    maybe_update_progress(job_id, %{progress_percent: 0.0, progress_status: initial_status})

    fn attrs ->
      maybe_update_progress(job_id, attrs)
    end
  end

  defp maybe_reset_last_error(_media_item, false), do: :ok
  defp maybe_reset_last_error(%{last_error: nil}, true), do: :ok

  defp maybe_reset_last_error(media_item, true) do
    {:ok, _media_item} = Media.update_media_item(media_item, %{last_error: nil})
    :ok
  end

  defp should_skip_download_precheck?(%{livestream: false}), do: true

  defp should_skip_download_precheck?(_media_item), do: false

  defp skip_reason_for_not_pending(media_item) do
    source = media_item.source
    media_profile = source.media_profile

    cond do
      media_item.media_filepath ->
        :item_not_pending

      before_cutoff?(media_item, source) ->
        :format_or_profile_mismatch

      too_short?(media_item, source) ->
        :format_or_profile_mismatch

      too_long?(media_item, source) ->
        :format_or_profile_mismatch

      foreign_upload?(media_item, source) ->
        :format_or_profile_mismatch

      media_profile.shorts_behaviour == :exclude && media_item.short_form_content ->
        :format_or_profile_mismatch

      media_profile.shorts_behaviour == :only && !media_item.short_form_content ->
        :format_or_profile_mismatch

      media_profile.livestream_behaviour == :exclude && media_item.livestream ->
        :format_or_profile_mismatch

      media_profile.livestream_behaviour == :only && !media_item.livestream ->
        :format_or_profile_mismatch

      is_binary(source.title_filter_regex) or is_binary(source.description_filter_regex) ->
        :format_or_profile_mismatch

      true ->
        :item_not_pending
    end
  end

  defp before_cutoff?(media_item, source) when not is_nil(media_item.uploaded_at) do
    case Source.effective_download_cutoff_date(source) do
      %Date{} = cutoff_date -> Date.compare(DateTime.to_date(media_item.uploaded_at), cutoff_date) == :lt
      nil -> false
    end
  end

  defp before_cutoff?(_media_item, _source), do: false

  defp too_short?(media_item, %{min_duration_seconds: min_duration})
       when not is_nil(min_duration) and not is_nil(media_item.duration_seconds) do
    media_item.duration_seconds < min_duration
  end

  defp too_short?(_media_item, _source), do: false

  defp too_long?(media_item, %{max_duration_seconds: max_duration})
       when not is_nil(max_duration) and not is_nil(media_item.duration_seconds) do
    media_item.duration_seconds > max_duration
  end

  defp too_long?(_media_item, _source), do: false

  defp foreign_upload?(media_item, %{only_owner_uploads: true, owner_channel_id: owner_channel_id})
       when not is_nil(owner_channel_id) and not is_nil(media_item.channel_id) do
    media_item.channel_id != owner_channel_id
  end

  defp foreign_upload?(_media_item, _source), do: false

  defp maybe_replace_existing_manual_retry(media_item, job_args) do
    if Map.get(job_args, :reset_last_error) || Map.get(job_args, "reset_last_error") do
      Tasks.delete_pending_tasks_for(media_item)
    else
      :ok
    end
  end

  defp maybe_update_progress(nil, _attrs), do: :ok

  defp maybe_update_progress(job_id, attrs) do
    case Tasks.get_task_by_job_id(job_id) do
      nil ->
        :ok

      task ->
        percent = Map.get(attrs, :progress_percent)
        status = Map.get(attrs, :progress_status)
        now_ms = System.monotonic_time(:millisecond)
        last_ms = Process.get({:progress_updated_ms, job_id}, 0)
        last_percent = Process.get({:progress_percent, job_id})
        last_status = Process.get({:progress_status, job_id})

        should_update =
          is_nil(last_percent) ||
            percent == 100.0 ||
            status != last_status ||
            now_ms - last_ms >= 1_000 ||
            percent_change_exceeds_threshold?(percent, last_percent)

        if should_update do
          Process.put({:progress_updated_ms, job_id}, now_ms)
          Process.put({:progress_percent, job_id}, percent)
          Process.put({:progress_status, job_id}, status)

          Tasks.update_task_progress(task, attrs)
        else
          :ok
        end
    end
  end

  defp percent_change_exceeds_threshold?(nil, _last_percent), do: false

  defp percent_change_exceeds_threshold?(percent, last_percent) do
    abs(percent - last_percent) >= 2.0
  end

  defp compute_media_filesize(media_item) do
    case File.stat(media_item.media_filepath) do
      {:ok, %{size: size}} -> size
      _ -> nil
    end
  end

  defp get_redownloaded_at(true, _existing), do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp get_redownloaded_at(_, existing), do: existing

  defp action_on_error(media_item, job_id, message, should_force) do
    case DownloadError.classify(message) do
      {:rate_limited, progress_status} ->
        persist_download_failure(media_item, :transient, should_force)
        maybe_update_progress(job_id, %{progress_status: progress_status})
        Logger.error("yt-dlp download will not be retried: #{inspect(message)}")
        {:ok, :non_retry}

      {:permanent, progress_status} ->
        persist_download_failure(media_item, :permanent, should_force)
        maybe_update_progress(job_id, %{progress_status: progress_status})
        Logger.error("yt-dlp download will not be retried: #{inspect(message)}")
        {:ok, :non_retry}

      :transient ->
        persist_download_failure(media_item, :transient, should_force)
        {:error, :download_failed}
    end
  end

  defp persist_download_failure(media_item, error_type, should_force) do
    current_media_item = Repo.reload!(media_item)
    attrs = DownloadState.transition(current_media_item, {:failure, error_type, should_force})
    {:ok, _} = Media.update_media_item(current_media_item, attrs)
    :ok
  end

  # NOTE: I like this pattern of using the default value so that I don't have to
  # define it in config.exs (and friends). Consider using this elsewhere.
  defp run_user_script(event, media_item) do
    runner = Application.get_env(:pinchflat, :user_script_runner, UserScriptRunner)

    runner.run(event, media_item)
  end
end
