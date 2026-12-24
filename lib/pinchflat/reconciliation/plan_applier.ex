defmodule Pinchflat.Reconciliation.PlanApplier do
  @moduledoc """
  Executes a reviewed reconcile plan: moves/deletes files, backfills sidecars,
  and updates the corresponding `*_filepath` columns. Work is grouped per media
  item so one item failing doesn't abort the run; each plan item's row records
  what actually happened (done/skipped/failed). Rows whose `from_path` no longer
  matches the database (e.g. a download ran after planning) are skipped as stale.

  Media files are only ever moved — deletion rows exist solely for sidecars whose
  profile toggle is off, and the internal compressed metadata blob is never touched.
  """

  import Ecto.Query, warn: false

  require Logger

  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.Sources
  alias Pinchflat.Sources.Source
  alias Pinchflat.Media.FileReferences
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Media.SubtitleAvailability
  alias Pinchflat.Reconciliation
  alias Pinchflat.Metadata.NfoBuilder
  alias Pinchflat.Reconciliation.ReconcilePlan
  alias Pinchflat.Reconciliation.ReconcilePlanItem
  alias Pinchflat.Metadata.MetadataFileHelpers
  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.YtDlp.Media, as: YtDlpMedia
  alias Pinchflat.Utils.FilesystemUtils, as: FSUtils
  alias Pinchflat.Utils.MapUtils

  @doc """
  Applies every planned row of the given plan. Returns the plan marked as
  applied, with `error_count` reflecting rows that failed.

  Returns {:ok, %ReconcilePlan{}}
  """
  def apply_plan(%ReconcilePlan{} = plan) do
    rows =
      ReconcilePlanItem
      |> where(reconcile_plan_id: ^plan.id, status: :planned)
      |> where([rpi], rpi.action in [:move, :adopt, :backfill, :delete, :redownload])
      |> order_by(asc: :id)
      |> Repo.all()

    {media_item_rows, source_rows} = Enum.split_with(rows, & &1.media_item_id)

    media_item_rows
    |> Enum.group_by(& &1.media_item_id)
    |> apply_groups(fn {media_item_id, item_rows} -> apply_media_item_rows(media_item_id, item_rows) end)

    # Source-level rows are few; keep them serial (they run after the media items)
    source_rows
    |> Enum.group_by(& &1.source_id)
    |> Enum.each(fn {source_id, src_rows} -> apply_source_rows(source_id, src_rows) end)

    kickoff_podcast_exports(rows)
    finalize_plan(plan)
  end

  # Media-item groups are independent (keyed by media_item_id, each ending in its
  # own isolated DB write, with target collisions already filtered out at plan
  # time), so they can be applied in parallel. The expensive work is the
  # network-bound online/full backfills — parallelizing them is what turns a
  # 20-minute serial thumbnail/subtitle backfill into minutes. Concurrency is
  # bounded (tied to YT_DLP_WORKER_CONCURRENCY) so we don't hammer YouTube.
  #
  # At concurrency 1 we stay in-process rather than spawning a Task: the reconcile
  # apply runs inside the Ecto SQL sandbox in tests, and a spawned process
  # wouldn't share the sandbox connection. SQLite serializes writes regardless.
  defp apply_groups(groups, fun) do
    group_list = Map.to_list(groups)

    case backfill_concurrency() do
      1 ->
        Enum.each(group_list, fn {media_item_id, item_rows} = group ->
          try do
            fun.(group)
          rescue
            exception ->
              handle_group_failure(media_item_id, item_rows, {exception, __STACKTRACE__})
          catch
            :throw, value ->
              handle_group_failure(media_item_id, item_rows, {{:nocatch, value}, __STACKTRACE__})

            :exit, reason ->
              handle_group_failure(media_item_id, item_rows, reason)
          end
        end)

      max ->
        stream =
          Task.Supervisor.async_stream_nolink(
            Pinchflat.Reconciliation.TaskSupervisor,
            group_list,
            fun,
            max_concurrency: max,
            ordered: true,
            timeout: :timer.minutes(10),
            on_timeout: :kill_task
          )

        group_list
        |> Enum.zip(stream)
        |> Enum.each(fn
          {_group, {:ok, _result}} ->
            :ok

          {{media_item_id, item_rows}, {:exit, reason}} ->
            handle_group_failure(media_item_id, item_rows, reason)
        end)
    end
  end

  defp handle_group_failure(media_item_id, item_rows, reason) do
    detail = Reconciliation.format_exit_reason(reason)
    Logger.error("Reconcile apply task failed for media item ##{media_item_id}: #{detail}")

    row_ids = Enum.map(item_rows, & &1.id)
    now = DateTime.utc_now(:second)

    from(rpi in ReconcilePlanItem, where: rpi.id in ^row_ids and rpi.status == :planned)
    |> Repo.update_all(set: [status: :failed, detail: "Apply task failed: #{detail}", updated_at: now])
  end

  defp backfill_concurrency do
    Application.get_env(:pinchflat, :reconcile_backfill_concurrency, 1)
  end

  # ---- Per-media-item application ----

  defp apply_media_item_rows(media_item_id, rows) do
    media_item = Repo.preload(Media.get_media_item!(media_item_id), [:metadata, source: :media_profile])

    {changes, applied_rows, _} =
      Enum.reduce(rows, {%{}, [], media_item}, fn row, {changes_acc, applied_acc, item} ->
        case apply_media_item_row(item, row) do
          {:ok, new_changes} ->
            {Map.merge(changes_acc, new_changes, &merge_change/3), [{row, :done} | applied_acc], item}

          {:skipped, reason} ->
            mark_row(row, :skipped, reason)
            {changes_acc, applied_acc, item}

          {:error, reason} ->
            mark_row(row, :failed, reason)
            {changes_acc, applied_acc, item}
        end
      end)

    db_result =
      try do
        persist_media_item_changes(media_item, changes)
      rescue
        e ->
          Logger.error("Reconcile update exception for media item ##{media_item.id}: #{Exception.message(e)}")
          {:exception, Exception.message(e)}
      end

    case db_result do
      :ok ->
        Enum.each(applied_rows, fn {row, status} -> mark_row(row, status) end)

      {:error, %Ecto.Changeset{} = changeset} ->
        rollback_applied_moves(applied_rows)

        Enum.each(applied_rows, fn {row, _status} ->
          mark_row(row, :failed, "Database update failed: #{inspect(changeset.errors)}")
        end)

      {:error, reason} ->
        rollback_applied_moves(applied_rows)

        Enum.each(applied_rows, fn {row, _status} ->
          mark_row(row, :failed, "Database update failed: #{inspect(reason)}")
        end)

      {:exception, message} ->
        rollback_applied_moves(applied_rows)

        Enum.each(applied_rows, fn {row, _status} ->
          mark_row(row, :failed, "Database update raised exception: #{message}")
        end)
    end
  rescue
    Ecto.NoResultsError ->
      Enum.each(rows, &mark_row(&1, :skipped, "Media item no longer exists"))
  end

  # Subtitle changes accumulate as a map of lang => path-or-nil under :subtitle_changes
  defp merge_change(:subtitle_changes, existing, new), do: Map.merge(existing, new)
  defp merge_change(_key, _existing, new), do: new

  defp persist_media_item_changes(_media_item, changes) when changes == %{}, do: :ok

  defp persist_media_item_changes(media_item, changes) do
    {subtitle_changes, column_changes} = Map.pop(changes, :subtitle_changes, %{})

    attrs =
      if subtitle_changes == %{} do
        column_changes
      else
        current = MapUtils.from_nested_list(media_item.subtitle_filepaths)

        updated =
          current
          |> Map.merge(subtitle_changes)
          |> Enum.reject(fn {_lang, path} -> is_nil(path) end)
          |> Enum.map(fn {lang, path} -> [lang, path] end)

        Map.put(column_changes, :subtitle_filepaths, updated)
      end

    case Media.update_media_item(media_item, attrs) do
      {:ok, _updated} ->
        :ok

      {:error, changeset} ->
        Logger.error("Reconcile could not update media item ##{media_item.id}: #{inspect(changeset.errors)}")
        {:error, changeset}
    end
  end

  defp apply_media_item_row(%{source: %Source{archived_at: %DateTime{}}}, %{action: action})
       when action in [:delete, :redownload],
       do: {:skipped, "Archived channel files are kept"}

  defp apply_media_item_row(%{source: %Source{archived_at: %DateTime{}}}, %{action: :backfill, attribute: attribute})
       when attribute in ["thumbnail", "subtitles"],
       do: {:skipped, "An archived channel does not fetch media sidecars from YouTube"}

  defp apply_media_item_row(media_item, %{action: :move} = row) do
    case check_interrupted_media_move(media_item, row) do
      {:already_moved, change} ->
        {:ok, change}

      :not_already_moved ->
        with :ok <- verify_current_path(media_item, row),
             :ok <- verify_destination_free(row) do
          # If from_path is shared by another entity, copy instead of moving to prevent stranding
          move_or_copy =
            if FileReferences.shared?(row.from_path, media_item_id: media_item.id, active_sources_only: true) do
              FSUtils.cp_p(row.from_path, row.to_path)
            else
              FSUtils.move_p(row.from_path, row.to_path)
            end

          case move_or_copy do
            :ok -> {:ok, change_for_attribute(row.attribute, row.to_path)}
            {:error, reason} -> {:error, "Move failed: #{inspect(reason)}"}
          end
        end
    end
  end

  defp apply_media_item_row(media_item, %{action: :delete} = row) do
    with :ok <- verify_current_path_for_delete(media_item, row) do
      if FileReferences.shared?(row.from_path, media_item_id: media_item.id, active_sources_only: true) do
        {:ok, change_for_attribute(row.attribute, nil)}
      else
        case FSUtils.delete_file_and_remove_empty_directories(row.from_path) do
          :ok -> {:ok, change_for_attribute(row.attribute, nil)}
          {:error, reason} -> {:error, "Delete failed: #{inspect(reason)}"}
        end
      end
    end
  end

  defp apply_media_item_row(media_item, %{action: :backfill} = row) do
    with :ok <- verify_destination_free(row) do
      backfill_media_item_attribute(media_item, row)
    end
  end

  # Enqueues a forced re-download (same path as "Redownload Existing"): it
  # re-downloads to the current template, fixing both the format and the path,
  # and cleans up the old file itself. The job is inserted while the queues are
  # paused, so it waits and runs after the reconcile window closes — never
  # racing the moves. No filepath columns change here; the download updates them.
  defp apply_media_item_row(media_item, %{action: :redownload}) do
    case MediaDownloadWorker.kickoff_with_task(media_item, %{force: true}) do
      {:ok, _} -> {:ok, %{}}
      {:error, :duplicate_job} -> {:ok, %{}}
      {:error, reason} -> {:error, "Could not schedule re-download: #{inspect(reason)}"}
    end
  end

  defp check_interrupted_media_move(media_item, row) do
    current = current_path_for_attribute(media_item, row.attribute)

    if current == row.from_path and row.from_path != row.to_path and
         not File.exists?(row.from_path) and not is_nil(row.to_path) and File.exists?(row.to_path) do
      {:already_moved, change_for_attribute(row.attribute, row.to_path)}
    else
      :not_already_moved
    end
  end

  defp verify_current_path_for_delete(media_item, row) do
    current = current_path_for_attribute(media_item, row.attribute)

    if current != row.from_path do
      {:skipped, "Stale: file has moved since the plan was created"}
    else
      :ok
    end
  end

  # Rechecks the destination right before writing to close the gap between the
  # dry run and apply: a file created at the target since planning (Erlang's
  # rename/copy and File.write all clobber, and there's no exclusive rename) is
  # left untouched rather than overwritten. A target that is the same file as
  # the source (symlink/inode) is fine to proceed with.
  defp verify_destination_free(%{to_path: nil}), do: :ok

  defp verify_destination_free(%{to_path: to_path, from_path: from_path}) do
    cond do
      !File.exists?(to_path) -> :ok
      from_path && FSUtils.filepaths_reference_same_file?(from_path, to_path) -> :ok
      true -> {:skipped, "Target path is now occupied — re-run the dry run to re-plan"}
    end
  end

  # Moves/deletes only apply while the DB still agrees with the plan about where
  # the file is — a re-download or another process may have relocated it since
  defp verify_current_path(media_item, row) do
    current = current_path_for_attribute(media_item, row.attribute)

    cond do
      current != row.from_path -> {:skipped, "Stale: file has moved since the plan was created"}
      !File.exists?(row.from_path) -> {:skipped, "File no longer exists on disk"}
      true -> :ok
    end
  end

  defp current_path_for_attribute(media_item, "media"), do: media_item.media_filepath
  defp current_path_for_attribute(media_item, "thumbnail"), do: media_item.thumbnail_filepath
  defp current_path_for_attribute(media_item, "metadata"), do: media_item.metadata_filepath
  defp current_path_for_attribute(media_item, "nfo"), do: media_item.nfo_filepath

  defp current_path_for_attribute(media_item, "subtitle:" <> lang) do
    media_item.subtitle_filepaths
    |> MapUtils.from_nested_list()
    |> Map.get(lang)
  end

  defp change_for_attribute("media", path), do: %{media_filepath: path}
  defp change_for_attribute("thumbnail", path), do: %{thumbnail_filepath: path}
  defp change_for_attribute("metadata", path), do: %{metadata_filepath: path}
  defp change_for_attribute("nfo", path), do: %{nfo_filepath: path}
  defp change_for_attribute("subtitle:" <> lang, path), do: %{subtitle_changes: %{lang => path}}

  # ---- Media item backfills ----

  defp backfill_media_item_attribute(media_item, %{attribute: "nfo"} = row) do
    with {:ok, metadata} <- read_stored_metadata(media_item) do
      NfoBuilder.build_and_store_for_media_item(row.to_path, metadata)
      {:ok, %{nfo_filepath: row.to_path}}
    end
  end

  defp backfill_media_item_attribute(media_item, %{attribute: "metadata"} = row) do
    with {:ok, metadata} <- read_stored_metadata(media_item),
         {:ok, json} <- Phoenix.json_library().encode(metadata),
         :ok <- FSUtils.write_p(row.to_path, json) do
      {:ok, %{metadata_filepath: row.to_path}}
    else
      {:skipped, reason} -> {:skipped, reason}
      err -> {:error, "Could not write info.json: #{inspect(err)}"}
    end
  end

  @thumbnail_extensions ~w(.jpg .jpeg .webp .png)

  defp backfill_media_item_attribute(media_item, %{attribute: "thumbnail"} = row) do
    rootname = Path.rootname(row.to_path)
    format = media_item.source.media_profile.thumbnail_format

    command_opts =
      [output: "#{rootname}.%(ext)s"] ++
        DownloadOptionBuilder.build_youtube_options_for(media_item)

    case Sources.with_cookie_options(media_item.source, :metadata, fn addl_opts ->
           YtDlpMedia.download_thumbnail(
             media_item.original_url,
             command_opts,
             Keyword.put(addl_opts, :convert_thumbnail, format)
           )
         end) do
      {:ok, _} ->
        written_path =
          if File.exists?(row.to_path) do
            row.to_path
          else
            Enum.find(@thumbnail_extensions |> Enum.map(&(rootname <> &1)), &File.exists?/1)
          end

        if written_path do
          {:ok, %{thumbnail_filepath: written_path}}
        else
          {:error, "Thumbnail fetch reported success but no file was written"}
        end

      {:error, message, _exit_code} ->
        {:error, "Thumbnail fetch failed: #{inspect(message)}"}

      err ->
        {:error, "Thumbnail fetch failed: #{inspect(err)}"}
    end
  end

  defp backfill_media_item_attribute(media_item, %{attribute: "subtitles"} = row) do
    profile = media_item.source.media_profile
    rootname = row.to_path |> Path.rootname() |> Path.rootname()

    # Mirror how a real download names subtitles: yt-dlp derives the sub filename
    # from the media output template (replacing its extension with `.<lang>.<ext>`),
    # so pass the `%(ext)s` template shape the thumbnail backfill and downloads use.
    # `--write-auto-subs` is only added when the profile opts into auto-captions —
    # exactly as `DownloadOptionBuilder.subtitle_options/1` does — so the backfill
    # can't fetch subs a normal download wouldn't.
    command_opts =
      [sub_langs: profile.sub_langs, output: "#{rootname}.%(ext)s"] ++
        if(profile.download_auto_subs, do: [:write_auto_subs], else: [])

    command_opts = command_opts ++ DownloadOptionBuilder.build_youtube_options_for(media_item)

    case Sources.with_cookie_options(media_item.source, :metadata, fn addl_opts ->
           YtDlpMedia.download_subtitles(media_item.original_url, command_opts, addl_opts)
         end) do
      {:ok, _} ->
        case discover_subtitles(rootname) do
          empty when map_size(empty) == 0 ->
            # yt-dlp exits 0 even when the video has no subs in the requested
            # languages — record confirmed unavailability and surface a hint
            _ = SubtitleAvailability.record_check_result(media_item, profile, :none_matching)
            {:skipped, subtitles_unavailable_detail(profile)}

          subtitle_changes ->
            _ = SubtitleAvailability.record_check_result(media_item, profile, :available)
            {:ok, %{subtitle_changes: subtitle_changes}}
        end

      {:error, message, _exit_code} ->
        _ = SubtitleAvailability.record_check_result(media_item, profile, :unknown)
        {:error, "Subtitle fetch failed: #{inspect(message)}"}

      err ->
        _ = SubtitleAvailability.record_check_result(media_item, profile, :unknown)
        {:error, "Subtitle fetch failed: #{inspect(err)}"}
    end
  end

  defp backfill_media_item_attribute(_media_item, row) do
    {:error, "Unknown backfill attribute: #{row.attribute}"}
  end

  # Many sources (e.g. most YouTube channels) only publish auto-generated
  # captions, which need auto-subs enabled; point the user at that toggle
  defp subtitles_unavailable_detail(%{download_auto_subs: false, sub_langs: langs}) do
    "No manual #{langs} subtitles were available. If this source only has auto-generated " <>
      "captions, enable auto-generated subtitles in the media profile."
  end

  defp subtitles_unavailable_detail(%{sub_langs: langs}) do
    "yt-dlp found no #{langs} subtitles to download for this video."
  end

  defp discover_subtitles(rootname) do
    dir = Path.dirname(rootname)
    base = Path.basename(rootname)

    case File.ls(dir) do
      {:ok, filenames} ->
        filenames
        |> Enum.filter(fn name ->
          String.starts_with?(name, base <> ".") and String.ends_with?(name, ".srt")
        end)
        |> Map.new(fn name ->
          path = Path.join(dir, name)
          lang = path |> Path.rootname(".srt") |> Path.extname() |> String.trim_leading(".")
          {lang, path}
        end)

      _ ->
        %{}
    end
  end

  defp read_stored_metadata(%MediaItem{metadata: %{metadata_filepath: filepath}}) when is_binary(filepath) do
    if FSUtils.exists_and_nonempty?(filepath) do
      MetadataFileHelpers.read_compressed_metadata(filepath)
    else
      {:skipped, "Stored metadata is missing"}
    end
  end

  defp read_stored_metadata(_media_item), do: {:skipped, "Stored metadata is missing"}

  # ---- Source-level application ----

  defp apply_source_rows(source_id, rows) do
    source = Repo.preload(Sources.get_source!(source_id), [:metadata, :media_profile])

    {changes, applied_rows} =
      Enum.reduce(rows, {%{}, []}, fn row, {changes_acc, applied_acc} ->
        case apply_source_row(source, row) do
          {:ok, new_changes} ->
            {Map.merge(changes_acc, new_changes), [{row, :done} | applied_acc]}

          {:skipped, reason} ->
            mark_row(row, :skipped, reason)
            {changes_acc, applied_acc}

          {:error, reason} ->
            mark_row(row, :failed, reason)
            {changes_acc, applied_acc}
        end
      end)

    db_result =
      try do
        persist_source_changes(source, changes)
      rescue
        e ->
          Logger.error("Reconcile update exception for source ##{source.id}: #{Exception.message(e)}")
          {:exception, Exception.message(e)}
      end

    case db_result do
      :ok ->
        Enum.each(applied_rows, fn {row, status} ->
          mark_row(row, status, cleanup_adopted_artifact(source, row))
        end)

      {:error, %Ecto.Changeset{} = changeset} ->
        rollback_applied_moves(applied_rows)

        Enum.each(applied_rows, fn {row, _status} ->
          mark_row(row, :failed, "Database update failed: #{inspect(changeset.errors)}")
        end)

      {:error, reason} ->
        rollback_applied_moves(applied_rows)

        Enum.each(applied_rows, fn {row, _status} ->
          mark_row(row, :failed, "Database update failed: #{inspect(reason)}")
        end)

      {:exception, message} ->
        rollback_applied_moves(applied_rows)

        Enum.each(applied_rows, fn {row, _status} ->
          mark_row(row, :failed, "Database update raised exception: #{message}")
        end)
    end
  rescue
    Ecto.NoResultsError ->
      Enum.each(rows, &mark_row(&1, :skipped, "Source no longer exists"))
  end

  defp persist_source_changes(_source, changes) when changes == %{}, do: :ok

  defp persist_source_changes(source, changes) do
    case Sources.update_source(source, changes, run_post_commit_tasks: false) do
      {:ok, _} ->
        :ok

      {:error, changeset} ->
        Logger.error("Reconcile could not update source ##{source.id}: #{inspect(changeset.errors)}")
        {:error, changeset}
    end
  end

  # Record-only row: the series directory itself moved, no file operation
  defp apply_source_row(%Source{archived_at: %DateTime{}}, %{action: :delete}),
    do: {:skipped, "Archived channel files are kept"}

  defp apply_source_row(%Source{archived_at: %DateTime{}}, %{action: :backfill, attribute: "source_images"}),
    do: {:skipped, "An archived channel does not fetch series artwork from YouTube"}

  defp apply_source_row(source, %{action: :move, attribute: "series_directory"} = row) do
    if source.series_directory == row.from_path do
      {:ok, %{series_directory: row.to_path}}
    else
      {:skipped, "Stale: series directory changed since the plan was created"}
    end
  end

  defp apply_source_row(source, %{action: :move} = row) do
    case check_interrupted_source_move(source, row) do
      {:already_moved, change} ->
        {:ok, change}

      :not_already_moved ->
        with :ok <- verify_current_source_path(source, row),
             :ok <- verify_destination_free(row) do
          # If from_path is shared by another entity, copy instead of moving to prevent stranding
          move_or_copy =
            if FileReferences.shared?(row.from_path, source_id: source.id, active_sources_only: true) do
              FSUtils.cp_p(row.from_path, row.to_path)
            else
              FSUtils.move_p(row.from_path, row.to_path)
            end

          case move_or_copy do
            :ok -> {:ok, source_change_for_attribute(row.attribute, row.to_path)}
            {:error, reason} -> {:error, "Move failed: #{inspect(reason)}"}
          end
        end
    end
  end

  defp apply_source_row(source, %{action: :adopt} = row) do
    current = Map.get(source, source_attribute_column(row.attribute))

    with true <- current in [row.from_path, row.to_path],
         {:ok, %{type: :regular}} <- File.lstat(row.to_path),
         false <- FileReferences.shared?(row.to_path, source_id: source.id) do
      {:ok, source_change_for_attribute(row.attribute, row.to_path)}
    else
      _ -> {:skipped, "Source path or destination changed. Run a fresh scan to review it."}
    end
  end

  defp apply_source_row(source, %{action: :delete} = row) do
    with :ok <- verify_recorded_source_path(source, row) do
      if FileReferences.shared?(row.from_path, source_id: source.id, active_sources_only: true) do
        {:ok, source_change_for_attribute(row.attribute, nil)}
      else
        case FSUtils.delete_file_and_remove_empty_directories(row.from_path) do
          :ok -> {:ok, source_change_for_attribute(row.attribute, nil)}
          {:error, reason} -> {:error, "Delete failed: #{inspect(reason)}"}
        end
      end
    end
  end

  defp apply_source_row(source, %{action: :backfill, attribute: "source_nfo"} = row) do
    with :ok <- verify_destination_free(row) do
      case Repo.preload(source, :metadata).metadata do
        %{metadata_filepath: filepath} when is_binary(filepath) ->
          with {:ok, metadata} <- MetadataFileHelpers.read_compressed_metadata(filepath) do
            NfoBuilder.build_and_store_for_source(row.to_path, metadata, source.custom_name)
            {:ok, %{nfo_filepath: row.to_path}}
          end

        _ ->
          {:skipped, "Stored source metadata is missing"}
      end
    end
  end

  # Source images require a metadata fetch, which Refresh Metadata already does
  defp apply_source_row(source, %{action: :backfill, attribute: "source_images"}) do
    case Pinchflat.Metadata.SourceMetadataStorageWorker.kickoff_with_task(source) do
      {:ok, _} -> {:ok, %{}}
      {:error, :duplicate_job} -> {:ok, %{}}
      {:error, reason} -> {:error, "Could not schedule metadata refresh: #{inspect(reason)}"}
    end
  end

  defp apply_source_row(_source, row) do
    {:error, "Unknown source action/attribute: #{row.action}/#{row.attribute}"}
  end

  defp cleanup_adopted_artifact(%Source{archived_at: nil}, %{action: :adopt} = row) do
    with false <- FileReferences.shared?(row.from_path, []),
         {:ok, %{type: :regular, size: size} = old} <- File.lstat(row.from_path),
         {:ok, %{type: :regular, size: ^size} = target} <- File.lstat(row.to_path),
         true <- old.inode != target.inode or old.major_device != target.major_device,
         true <- identical_artifact_contents?(row.from_path, row.to_path),
         true <- artifact_unchanged?(row.from_path, old) and artifact_unchanged?(row.to_path, target),
         :ok <- FSUtils.delete_file_and_remove_empty_directories(row.from_path) do
      "Using the destination file. Removed the identical old copy."
    else
      _ -> "Using the destination file. Any old copy was retained."
    end
  rescue
    File.Error -> "Using the destination file. The old copy could not be checked for cleanup."
  end

  defp cleanup_adopted_artifact(_source, %{action: :adopt}), do: "Using the destination file. Archived files were kept."
  defp cleanup_adopted_artifact(_source, _row), do: nil

  defp artifact_unchanged?(path, before) do
    case File.lstat(path) do
      {:ok, current} -> %{current | atime: before.atime} == before
      _ -> false
    end
  end

  defp identical_artifact_contents?(from_path, to_path) do
    from_path
    |> File.stream!(64_000)
    |> Stream.zip(File.stream!(to_path, 64_000))
    |> Enum.all?(fn {left, right} -> left == right end)
  end

  defp check_interrupted_source_move(source, row) do
    current = Map.get(source, source_attribute_column(row.attribute))

    if current == row.from_path and row.from_path != row.to_path and
         not File.exists?(row.from_path) and not is_nil(row.to_path) and File.exists?(row.to_path) do
      {:already_moved, source_change_for_attribute(row.attribute, row.to_path)}
    else
      :not_already_moved
    end
  end

  defp verify_recorded_source_path(source, row) do
    current = Map.get(source, source_attribute_column(row.attribute))

    if current != row.from_path do
      {:skipped, "Stale: file has moved since the plan was created"}
    else
      :ok
    end
  end

  defp verify_current_source_path(source, row) do
    current = Map.get(source, source_attribute_column(row.attribute))

    cond do
      current != row.from_path -> {:skipped, "Stale: file has moved since the plan was created"}
      !File.exists?(row.from_path) -> {:skipped, "File no longer exists on disk"}
      true -> :ok
    end
  end

  defp source_attribute_column("source_nfo"), do: :nfo_filepath
  defp source_attribute_column("source_poster"), do: :poster_filepath
  defp source_attribute_column("source_fanart"), do: :fanart_filepath
  defp source_attribute_column("source_banner"), do: :banner_filepath

  defp source_change_for_attribute(attribute, path) do
    %{source_attribute_column(attribute) => path}
  end

  defp rollback_applied_moves(applied_rows) do
    Enum.each(applied_rows, fn {row, _status} ->
      if (row.action == :move and row.attribute != "series_directory" and row.from_path) && row.to_path do
        from_exists = File.exists?(row.from_path)
        to_exists = File.exists?(row.to_path)

        cond do
          # The file was copied (shared); source is still there, clean up uncommitted destination copy
          from_exists and to_exists ->
            FSUtils.delete_file_and_remove_empty_directories(row.to_path)

          # The file was moved; source is gone, restore it from destination
          not from_exists and to_exists ->
            FSUtils.move_p(row.to_path, row.from_path)

          true ->
            :ok
        end
      end
    end)
  end

  # ---- Wrap-up ----

  defp mark_row(row, status, detail \\ nil) do
    attrs = if detail, do: %{status: status, detail: detail}, else: %{status: status}

    try do
      {:ok, _} = Reconciliation.update_plan_item(row, attrs)
    rescue
      _ -> :ok
    end
  end

  defp kickoff_podcast_exports(_rows), do: :ok

  defp finalize_plan(plan) do
    failed_count =
      ReconcilePlanItem
      |> where(reconcile_plan_id: ^plan.id, status: :failed)
      |> Repo.aggregate(:count)

    Reconciliation.update_plan(plan, %{
      status: :applied,
      applied_at: DateTime.utc_now(:second),
      error_count: failed_count
    })
  end
end
