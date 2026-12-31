defmodule Pinchflat.SlowIndexing.SlowIndexingHelpers do
  @moduledoc """
  Methods for performing slow indexing tasks and managing the indexing process.

  Many of these methods are made to be kickoff or be consumed by workers.
  """

  use Pinchflat.Media.MediaQuery

  require Logger

  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.Tasks
  alias Pinchflat.Sources
  alias Pinchflat.Sources.Source
  alias Pinchflat.Sources.PlaylistFiles
  alias Pinchflat.Sources.PlaylistMemberships
  alias Pinchflat.Sources.SourceRemoval
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.YtDlp.MediaCollection
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.Downloading.DownloadingHelpers
  alias Pinchflat.SlowIndexing.FileFollowerServer
  alias Pinchflat.SlowIndexing.PlaylistCheckCache
  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.SlowIndexing.MediaCollectionIndexingWorker
  alias Pinchflat.Metadata.SourceMetadataStorageWorker
  alias Pinchflat.Settings.PendingMediaItemOptions

  alias Pinchflat.YtDlp.Media, as: YtDlpMedia

  @doc """
  Kills old indexing tasks and starts a new task to index the media collection.

  The job is delayed based on the source's `index_frequency_minutes` setting unless
  one of the following is true:
    - The `force` option is set to true
    - The source has never been indexed before
    - The source has been indexed before, but the last indexing job was more than
      `index_frequency_minutes` ago

  Returns {:ok, %Task{}}
  """
  def kickoff_indexing_task(%Source{} = source, job_args \\ %{}, job_opts \\ []) do
    job_offset_seconds = if job_args[:force], do: 0, else: calculate_job_offset_seconds(source)

    Tasks.delete_pending_tasks_for(source, "MediaCollectionIndexingWorker", include_executing: true)

    MediaCollectionIndexingWorker.kickoff_with_task(source, job_args, job_opts ++ [schedule_in: job_offset_seconds])
  end

  @doc """
  A helper method to delete all indexing-related tasks for a source.
  Optionally, you can include executing tasks in the deletion process.

  Returns :ok
  """
  def delete_indexing_tasks(%Source{} = source, opts \\ []) do
    include_executing = Keyword.get(opts, :include_executing, false)

    Tasks.delete_pending_tasks_for(source, "FastIndexingWorker", include_executing: include_executing)
    Tasks.delete_pending_tasks_for(source, "MediaCollectionIndexingWorker", include_executing: include_executing)
  end

  @doc """
  Given a media source, creates (indexes) the media by creating media_items for each
  media ID in the source. Afterward, kicks off a download task for each pending media
  item belonging to the source. Returns a list of media items or changesets
  (if the media item couldn't be created), or `:source_removed` when YouTube
  reports the content removed (see `Pinchflat.Sources.SourceRemoval`).

  Indexing is slow and usually returns a list of all media data at once for record creation.
  To help with this, we use a file follower to watch the file that yt-dlp writes to
  so we can create media items as they come in. This parallelizes the process and adds
  clarity to the user experience. This has a few things to be aware of which are documented
  below in the file watcher setup method.

  YouTube channels are indexed one tab at a time (videos, shorts, streams) as separate
  yt-dlp invocations. This matters because `--break-on-existing` aborts the whole yt-dlp
  process — not just the current tab — so indexing a bare channel URL with a download
  archive would stop at the first known video and never reach the shorts or streams tabs.
  Indexing each tab separately (with an archive filtered to that tab's content type) lets
  the early-abort optimization work per-tab without starving the others.

  Additionally, in the case of a repeat index we create a download archive file of
  media IDs we've already indexed that were published before the last successful index
  (less a small overlap). yt-dlp stops at the first of those, so a scheduled run only
  reads what was published since the previous one.

  Playlists can be in any order, so they never stop early. Instead, their archive lists
  videos already known to be older than the source's download window, which yt-dlp then
  skips without fetching (see `PlaylistCheckCache`).

  No download archive is used if the indexing was forced by the user.

  NOTE: downloads are only enqueued if the source is set to download media. Downloads are
  also enqueued for ALL pending media items, not just the ones that were indexed in this
  job run. This should ensure that any stragglers are caught if, for some reason, they
  weren't enqueued or somehow got de-queued.

  Available options:
    - `was_forced`: Whether the indexing was forced by the user
    - `progress`: Optional callback that receives status messages during indexing

  Returns [%MediaItem{} | %Ecto.Changeset{}] | {:error, reason}
  """
  def index_and_enqueue_download_for_media_items(source, opts \\ [])

  def index_and_enqueue_download_for_media_items(%Source{collection_type: :video} = source, opts) do
    report_progress(opts, "Reading video details")
    source = Repo.preload(source, :media_profile)
    was_forced = Keyword.get(opts, :was_forced, false)

    command_opts =
      base_indexing_options(source) ++
        build_download_archive_options(source, was_forced, :all) ++ build_index_cutoff_options(source, :all)

    result =
      Sources.with_cookie_options(
        source,
        :indexing,
        [base_opts: [raw_metadata: true, expected_exit_codes: [1]]],
        fn runner_opts ->
          MediaCollection.get_media_attributes_for_collection(source.original_url, command_opts, runner_opts)
        end
      )

    with {:ok, metadata} <-
           handle_removed_source(source, check_video_placeholder(source, result, command_opts)) do
      report_progress(opts, "Saving indexed media")
      persist_single_video_index(source, metadata, command_opts)
    end
  end

  def index_and_enqueue_download_for_media_items(%Source{} = source, opts) do
    report_progress(opts, "Preparing to index")
    source = Repo.preload(source, :media_profile)
    urls = Enum.map(indexing_urls_for(source), fn {url, _content_type} -> url end)
    translated_titles = MediaCollection.get_source_translated_titles(source, urls)
    # Before indexing, so downloads started by this run already see the memberships.
    maybe_refresh_playlist_memberships(source)
    result = setup_file_watcher_and_kickoff_indexing(source, opts, translated_titles)

    with {:ok, media_attributes} <- handle_removed_source(source, result) do
      report_progress(opts, "Saving #{length(media_attributes)} indexed entries")
      persist_indexed_media(Repo.reload!(source), media_attributes, translated_titles)
    end
  end

  # With --ignore-no-formats-error, yt-dlp can return a placeholder and hide the
  # removal error. Check again only for that response, keeping the existing
  # indexing behavior for temporary failures and access restrictions.
  defp check_video_placeholder(source, {:ok, [%{"title" => "youtube video #" <> _}]} = result, command_opts) do
    checked =
      Sources.with_cookie_options(
        source,
        :indexing,
        [base_opts: [raw_metadata: true, expected_exit_codes: [1], strict_availability: true]],
        fn runner_opts ->
          MediaCollection.get_media_attributes_for_collection(source.original_url, command_opts, runner_opts)
        end
      )

    if SourceRemoval.removal_message(checked), do: checked, else: result
  end

  defp check_video_placeholder(_source, result, _command_opts), do: result

  # When YouTube says the content is gone, the source is turned off and
  # `:source_removed` is returned. Any other failure raises as before, so the
  # job's normal retries still apply.
  defp handle_removed_source(_source, {:ok, _value} = result), do: result

  defp handle_removed_source(source, error) do
    case SourceRemoval.removal_message(error) do
      nil ->
        raise MatchError, term: error

      message ->
        SourceRemoval.mark_removed(source, message)
        :source_removed
    end
  end

  defp maybe_refresh_playlist_memberships(%Source{collection_type: :channel} = source)
       when source.playlist_subfolders or source.playlist_files or source.excluded_playlist_ids != [] or
              source.playlist_filter_mode == :include do
    case PlaylistMemberships.refresh(source) do
      {:ok, count} ->
        Logger.info("Recorded #{count} playlist memberships for source #{source.id}")

      error when not source.playlist_exclusions_synced ->
        raise "Could not load the selected playlists for source #{source.id}: #{inspect(error)}"

      error ->
        Logger.warning("Could not refresh playlist memberships for source #{source.id}: #{inspect(error)}")
    end

    PlaylistFiles.sync(source)
  end

  # Also removes playlist files left from when the option was on.
  defp maybe_refresh_playlist_memberships(%Source{collection_type: type} = source) when type in [:channel, :playlist],
    do: PlaylistFiles.sync(source)

  defp maybe_refresh_playlist_memberships(_source), do: :ok

  defp persist_single_video_index(source, metadata, command_opts) do
    case Repo.transaction(fn ->
           query = from(s in Source, where: s.id == ^source.id)
           query = if Pinchflat.Database.postgres?(), do: lock(query, "FOR UPDATE"), else: query
           current = Repo.one!(query)
           identity_fields = [:collection_type, :collection_id, :original_url, :media_profile_id]

           if Map.take(source, identity_fields) != Map.take(current, identity_fields) do
             Repo.rollback(:source_changed_during_indexing)
           end

           # Keep name resolution, offline prediction and queueing under the same
           # short write lock; the network fetch has already finished.
           media_attributes =
             Enum.map(metadata, fn attrs ->
               updated = Sources.resolve_intake_video_title(current, attrs["id"], attrs["title"])
               {:ok, attrs} = refresh_video_prediction(source, updated, attrs, command_opts)
               single_video_attributes(attrs, current)
             end)

           persist_indexed_media(Repo.reload!(current), media_attributes)
         end) do
      {:ok, result} ->
        result

      {:error, :source_changed_during_indexing} ->
        Logger.info("Discarding stale single-video index for source #{source.id}")
        []
    end
  end

  defp persist_indexed_media(source, media_attributes, translated_titles \\ %{}) do
    result =
      Enum.map(media_attributes, fn media_attrs ->
        translated_title = MediaCollection.translated_title_for(media_attrs, translated_titles)

        case Media.create_media_item_from_backend_attrs(source, media_attrs, translated_title) do
          {:ok, media_item} -> media_item
          {:error, changeset} -> changeset
        end
      end)

    materialized_items = Enum.filter(result, &match?(%MediaItem{}, &1))

    case apply_pending_item_options(source, materialized_items) do
      {:error, reason} ->
        {:error, {:pending_item_options, reason}}

      options_result ->
        enqueued_download_count =
          case options_result do
            :ok -> DownloadingHelpers.enqueue_pending_download_tasks(source)
            {:applied, count} -> count
          end

        update_source_after_indexing(source)

        Logger.info(
          "indexing_completed source_id=#{source.id} indexed_media_count=#{length(media_attributes)} " <>
            "created_media_count=#{Enum.count(result, &match?(%MediaItem{}, &1))} " <>
            "pending_downloads_enqueued=#{enqueued_download_count} download_media=#{source.download_media}"
        )

        result
    end
  end

  defp apply_pending_item_options(%Source{collection_type: :video} = source, media_items) do
    results = Enum.map(media_items, &PendingMediaItemOptions.apply_for_item/1)

    case Enum.find(results, &match?({:error, _reason}, &1)) do
      nil ->
        if Enum.any?(results, &match?({:ok, outcome} when outcome in [:queued, :already_queued], &1)) do
          {:applied, Enum.count(results, &match?({:ok, :queued}, &1))}
        else
          :ok
        end

      {:error, reason} ->
        Logger.warning("pending_item_options_apply_failed source_id=#{source.id} reason=#{inspect(reason)}")

        {:error, reason}
    end
  end

  defp apply_pending_item_options(_source, _media_items), do: :ok

  # The file follower is a GenServer that watches a file for new lines and
  # processes them. This works well, but we have to be resilliant to partially-written
  # lines (ie: you should gracefully fail if you can't parse a line).
  #
  # This works in-tandem with the normal (blocking) media indexing behaviour. When
  # the `setup_file_watcher_and_kickoff_indexing` method completes it'll return the
  # FULL result to the caller for parsing. Ideally, every item in the list will have already
  # been processed by the file follower, but if not, the caller handles creation
  # of any media items that were missed/initially failed.
  #
  # It attempts a graceful shutdown of the file follower after the indexing is done,
  # but the FileFollowerServer will also stop itself if it doesn't see any activity
  # for a sufficiently long time.
  defp setup_file_watcher_and_kickoff_indexing(source, opts, translated_titles) do
    was_forced = Keyword.get(opts, :was_forced, false)

    base_command_opts = base_indexing_options(source) |> Enum.reject(&match?({:output, _}, &1))

    results =
      Enum.map(indexing_urls_for(source), fn {url, content_type} ->
        command_opts =
          [
            output:
              DownloadOptionBuilder.build_output_path_for(%MediaItem{
                source: source,
                short_form_content: content_type == :shorts
              })
          ] ++
            base_command_opts ++
            build_download_archive_options(source, was_forced, content_type) ++
            build_index_cutoff_options(source, content_type)

        checked_filepath = playlist_checked_filepath(source)

        command_opts =
          if checked_filepath do
            command_opts ++ [{:print_to_file, "pre_process:%(id)s %(upload_date)s"}, checked_filepath]
          else
            command_opts
          end

        stage = indexing_stage(content_type)
        report_progress(opts, stage)
        progress_state = :atomics.new(2, signed: false)
        ticker = start_progress_ticker(opts, stage, progress_state, source, checked_filepath)

        on_entry = fn ->
          count = :atomics.add_get(progress_state, 1, 1)

          if count == 1 and :atomics.compare_exchange(progress_state, 2, 0, 1) == :ok do
            report_progress(opts, format_entry_progress(stage, 1))
          end
        end

        try do
          run_indexing_command(source, url, content_type, command_opts, translated_titles, on_entry)
        after
          stop_progress_ticker(ticker)
          if checked_filepath, do: PlaylistCheckCache.record(source, checked_filepath)
        end
      end)

    {successes, errors} = Enum.split_with(results, &match?({:ok, _}, &1))

    # Real errors must not mark a partial index complete.
    case errors do
      [first_error | _] ->
        first_error

      [] ->
        media_attributes =
          successes
          |> Enum.flat_map(fn {:ok, media_attributes} -> media_attributes end)
          |> Enum.uniq_by(& &1.media_id)

        {:ok, media_attributes}
    end
  end

  defp base_indexing_options(source) do
    [output: DownloadOptionBuilder.build_output_path_for(source)] ++
      build_single_video_options(source) ++
      DownloadOptionBuilder.build_quality_options_for(source) ++
      DownloadOptionBuilder.build_youtube_options_for(source) ++
      build_dateafter_options(source)
  end

  defp indexing_stage(:videos), do: "Reading videos"
  defp indexing_stage(:shorts), do: "Reading Shorts"
  defp indexing_stage(:streams), do: "Reading streams"
  defp indexing_stage(_), do: "Reading collection"

  # Matching videos are written to the output file. This second file gets every
  # video yt-dlp looks at, including the ones it then rejects as too old.
  defp playlist_checked_filepath(%Source{collection_type: :playlist}),
    do: FilesystemUtils.generate_metadata_tmpfile(:txt)

  defp playlist_checked_filepath(_source), do: nil

  defp report_progress(opts, status) do
    if progress = opts[:progress], do: progress.(status)
  end

  defp format_entry_progress(stage, 1), do: "#{stage} (1 entry read)"
  defp format_entry_progress(stage, count), do: "#{stage} (#{count} entries read)"

  defp start_progress_ticker(opts, stage, progress_state, source, checked_filepath) do
    if is_function(opts[:progress], 1) do
      interval_ms = Keyword.get(opts, :progress_interval_ms, 30_000)

      # Saving on each tick keeps the cache if the app restarts during a long run.
      count_checked = fn ->
        if checked_filepath, do: PlaylistCheckCache.record(source, checked_filepath), else: 0
      end

      {:ok, pid} =
        Task.start_link(fn ->
          progress_ticker_loop(opts, stage, progress_state, count_checked, interval_ms, 0)
        end)

      pid
    end
  end

  defp progress_ticker_loop(opts, stage, progress_state, count_checked, interval_ms, last_checked) do
    receive do
      {:stop, caller} ->
        send(caller, {:progress_ticker_stopped, self()})
    after
      interval_ms ->
        checked = count_checked.()
        count = :atomics.get(progress_state, 1)
        last_reported = :atomics.get(progress_state, 2)

        cond do
          # Videos outside the download window only move the checked count.
          checked > count and (checked > last_checked or count > last_reported) ->
            :atomics.put(progress_state, 2, count)
            report_progress(opts, format_checked_progress(stage, count, checked))

          count > last_reported and :atomics.compare_exchange(progress_state, 2, last_reported, count) == :ok ->
            report_progress(opts, format_entry_progress(stage, count))

          true ->
            :ok
        end

        progress_ticker_loop(opts, stage, progress_state, count_checked, interval_ms, checked)
    end
  end

  defp format_checked_progress(stage, count, checked),
    do: "#{stage} (#{count} in range, #{checked} videos checked)"

  defp stop_progress_ticker(nil), do: :ok

  defp stop_progress_ticker(pid) when is_pid(pid) do
    ref = Process.monitor(pid)
    send(pid, {:stop, self()})

    receive do
      {:progress_ticker_stopped, ^pid} ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        :ok
    after
      1_000 ->
        Process.demonitor(ref, [:flush])
        :ok
    end
  end

  defp run_indexing_command(source, url, content_type, command_opts, translated_titles, on_entry) do
    {:ok, pid} = FileFollowerServer.start_link()

    handler = fn filepath ->
      setup_file_follower_watcher(pid, filepath, source, content_type, translated_titles, on_entry)
    end

    # Exit code 1 is declared as expected so the runner logs it at debug instead
    # of error — failures are logged here instead, where we can tell a channel
    # legitimately missing a shorts/streams tab apart from a real error.
    base_runner_opts = [
      source: source,
      content_type: content_type,
      file_listener_handler: handler,
      expected_exit_codes: [1]
    ]

    result =
      Sources.with_cookie_options(source, :indexing, [base_opts: base_runner_opts], fn runner_opts ->
        MediaCollection.get_media_attributes_for_collection(url, command_opts, runner_opts)
      end)

    # Finish streaming writes before the caller persists the corrected final predictions.
    monitor = Process.monitor(pid)
    FileFollowerServer.stop(pid)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end

    case result do
      {:ok, media_attributes} ->
        {:ok, media_attributes}

      err ->
        log_indexing_failure(url, err)

        if content_type in [:videos, :shorts, :streams] and missing_channel_tab?(err) do
          {:ok, []}
        else
          err
        end
    end
  end

  defp refresh_video_prediction(source, updated_source, attrs, command_opts) do
    media = single_video_attributes(attrs, source)

    item = %MediaItem{
      source: updated_source,
      short_form_content: media.short_form_content,
      playlist_index: media.playlist_index
    }

    output = DownloadOptionBuilder.build_output_path_for(item)

    if DownloadOptionBuilder.build_output_path_for(source) == output do
      {:ok, attrs}
    else
      filepath = FilesystemUtils.generate_metadata_tmpfile(:json)
      File.write!(filepath, Phoenix.json_library().encode!(attrs))

      try do
        prediction_opts =
          [{:output, output} | Enum.reject(command_opts, &match?({:output, _}, &1))] ++
            DownloadOptionBuilder.build_config_file_options_for(item)

        case YtDlpMedia.predict_filepath_from_metadata(source.original_url, filepath, prediction_opts) do
          {:ok, filename} when is_binary(filename) and filename != "" ->
            {:ok, Map.put(attrs, "filename", filename)}

          {:ok, _} ->
            {:error, :missing_predicted_filepath}

          error ->
            error
        end
      after
        File.rm(filepath)
      end
    end
  end

  defp single_video_attributes(attrs, source) do
    if Source.other_site?(source),
      do: YtDlpMedia.response_to_struct(attrs, nil, content_type: :videos),
      else: YtDlpMedia.response_to_struct(attrs)
  end

  # A channel not having a shorts/streams/live tab is a normal state of affairs,
  # not something to warn about on every scheduled index.
  defp log_indexing_failure(url, {:error, message, _status} = err) when is_binary(message) do
    if missing_channel_tab?(err) do
      Logger.debug("Indexing skipped for #{url}: #{String.trim(message)}")
    else
      Logger.warning("Indexing failed for #{url}: #{inspect(err)}")
    end
  end

  defp log_indexing_failure(url, err) do
    Logger.warning("Indexing failed for #{url}: #{inspect(err)}")
  end

  defp missing_channel_tab?({:error, message, _status}) when is_binary(message),
    do: message =~ ~r/does not have a \S+ tab/

  defp missing_channel_tab?(_error), do: false

  # YouTube channels are indexed one content tab at a time because `--break-on-existing`
  # aborts the entire yt-dlp process, not just the current tab — indexing a bare channel
  # URL with a download archive stops at the first known video and never reaches the
  # shorts or streams tabs (see moduledoc). Channels whose URL already names a tab are
  # respected as-is, and playlists/non-YouTube sources are passed through untouched.
  defp indexing_urls_for(%Source{collection_type: :channel} = source) do
    explicit_tab = explicit_channel_tab(source.original_url)

    cond do
      not String.contains?(source.original_url, "youtube.com") ->
        [{source.original_url, :all}]

      explicit_tab ->
        [{source.original_url, explicit_tab}]

      true ->
        Enum.map([:videos, :shorts, :streams], fn tab ->
          {"https://www.youtube.com/channel/#{source.collection_id}/#{tab}", tab}
        end)
    end
  end

  defp indexing_urls_for(source), do: [{source.original_url, :all}]

  defp explicit_channel_tab(url) do
    case Regex.run(~r{youtube\.com/.+/(videos|shorts|streams|live)/?(?:\?.*)?$}, url) do
      [_, "videos"] -> :videos
      [_, "shorts"] -> :shorts
      [_, "streams"] -> :streams
      [_, "live"] -> :streams
      _ -> nil
    end
  end

  defp setup_file_follower_watcher(pid, filepath, source, content_type, translated_titles, on_entry) do
    FileFollowerServer.watch_file(pid, filepath, fn line ->
      case Phoenix.json_library().decode(line) do
        {:ok, media_attrs} ->
          Logger.debug("FileFollowerServer Handler: Got media #{inspect(media_attrs["id"])}")

          media_struct =
            YtDlpMedia.response_to_struct(media_attrs, source, content_type: content_type, render_shorts: false)

          translated_title = MediaCollection.translated_title_for(media_struct, translated_titles)
          create_media_item_and_enqueue_download(source, media_struct, translated_title)
          on_entry.()

        err ->
          Logger.debug("FileFollowerServer Handler: Error decoding JSON: #{inspect(err)}")

          err
      end
    end)
  end

  defp create_media_item_and_enqueue_download(source, media_attrs, translated_title) do
    # Reload because the source may have been updated during the (long-running) indexing process
    # and important settings like `download_media` may have changed.
    source = Repo.reload!(source)

    case Media.create_media_item_from_backend_attrs(source, media_attrs, translated_title) do
      {:ok, %MediaItem{} = media_item} ->
        maybe_kickoff_download_if_pending(source, media_item)

      {:error, changeset} ->
        changeset
    end
  end

  # Find the difference between the current time and the last time the source was indexed
  defp calculate_job_offset_seconds(%Source{last_indexed_at: nil}), do: 0

  defp calculate_job_offset_seconds(source) do
    offset_seconds = DateTime.diff(DateTime.utc_now(), source.last_indexed_at, :second)
    index_frequency_seconds = source.index_frequency_minutes * 60

    max(0, index_frequency_seconds - offset_seconds)
  end

  # The download archive file works in tandem with --break-on-existing to stop
  # yt-dlp at the first video we already know that was published before the last
  # successful index (see `get_media_items_for_download_archive`). Newer videos are
  # never in the archive, so they're always read. The archive only contains media
  # matching the content tab being indexed — a short in the videos tab's archive
  # would never match anything.
  #
  # From there, we format the media IDs in the way that yt-dlp expects (ie: "<extractor> <media_id>")
  # and return the filepath to the caller.
  defp create_download_archive_file(media_ids) do
    tmpfile = FilesystemUtils.generate_metadata_tmpfile(:txt)
    archive_contents = Enum.map_join(media_ids, "\n", &"youtube #{&1}")

    case File.write(tmpfile, archive_contents) do
      :ok -> {:ok, tmpfile}
      err -> err
    end
  end

  # The overlap re-reads videos published shortly before the last index. It covers
  # videos that only have an upload day, and listings that show up late. The limit
  # keeps a stopping point even if some of the newest candidates were deleted.
  @incremental_overlap_days 2
  defp get_media_items_for_download_archive(source, content_type) do
    boundary = DateTime.add(source.last_indexed_at, -@incremental_overlap_days, :day)

    MediaQuery.new()
    |> where(^MediaQuery.for_source(source))
    |> where(^content_type_filter(content_type))
    |> where([mi], mi.uploaded_at < ^boundary)
    |> order_by(desc: :uploaded_at)
    |> limit(50)
    |> Repo.all()
  end

  defp content_type_filter(:videos), do: dynamic([mi], mi.short_form_content == false and mi.livestream == false)
  defp content_type_filter(:shorts), do: dynamic([mi], mi.short_form_content == true)
  defp content_type_filter(:streams), do: dynamic([mi], mi.livestream == true)
  defp content_type_filter(:all), do: dynamic(true)

  # `--dateafter` only rejects older videos; without `--break-on-reject` yt-dlp keeps
  # extracting every entry until the end of the listing, so a channel tab still walks
  # its whole catalogue. `--break-on-reject` ends the tab at the first rejected video,
  # and `--break-match-filters` does the same for an indexing cutoff date. Either way
  # the crawl must stop at the scan date, because everything past it was already being
  # skipped - the same videos stay indexed, only the wasted extractions stop.
  #
  # Early abort is only safe when the listing is newest-first, which is only
  # guaranteed for YouTube channel tabs — playlists are ordered arbitrarily and
  # non-YouTube sources make no ordering promise. Both of those index with an
  # `:all` content type, so matching on tab content types gates this to YouTube
  # channels.
  #
  # yt-dlp ORs repeated match filters, so this breaks only when a video HAS an
  # upload date and it's older than the cutoff. The `!upload_date` clause keeps
  # entries without one (eg: upcoming premieres) from tripping the break.
  defp build_index_cutoff_options(%Source{index_cutoff_date: %Date{} = cutoff_date}, content_type)
       when content_type in [:videos, :shorts, :streams] do
    formatted_date = Calendar.strftime(cutoff_date, "%Y%m%d")

    [
      # Date-range rejection happens before match filters, so it must also stop the crawl.
      :break_on_reject,
      break_match_filters: "upload_date >= #{formatted_date}",
      break_match_filters: "!upload_date"
    ]
  end

  # `--break-on-reject` is added here so it lands after the archive options and
  # appears once even when an indexing cutoff also applies.
  defp build_index_cutoff_options(%Source{} = source, content_type)
       when content_type in [:videos, :shorts, :streams] do
    case calculate_effective_scan_date(source) do
      nil -> []
      %Date{} -> [:break_on_reject]
    end
  end

  defp build_index_cutoff_options(_source, _content_type), do: []

  @dateafter_buffer_days 3

  # A download archive is only used to make repeat work cheaper, so never when the
  # user forced the index. Channels also stop at the first archived video.
  defp build_download_archive_options(_source, true, _content_type), do: []
  defp build_download_archive_options(%Source{collection_type: :video}, _was_forced, _content_type), do: []

  # Not limited to sources that finished an index: an interrupted run also
  # leaves a cache behind, and its retry should not start over.
  defp build_download_archive_options(%Source{collection_type: :playlist} = source, _was_forced, _content_type) do
    case playlist_ids_to_skip(source) do
      [] -> []
      media_ids -> archive_options(source, media_ids)
    end
  end

  defp build_download_archive_options(%Source{last_indexed_at: nil}, _was_forced, _content_type), do: []

  defp build_download_archive_options(source, _was_forced, content_type) do
    media_ids = source |> get_media_items_for_download_archive(content_type) |> Enum.map(& &1.media_id)

    case archive_options(source, media_ids) do
      [] -> []
      options -> [:break_on_existing] ++ options
    end
  end

  # The archive is an optimization, so if the file can't be written we index
  # without one rather than passing a bad option to yt-dlp or failing the run.
  defp archive_options(source, media_ids) do
    case create_download_archive_file(media_ids) do
      {:ok, archive_file} ->
        [download_archive: archive_file]

      {:error, err} ->
        Logger.warning("Unable to write download archive file for source ##{source.id}: #{inspect(err)}")

        []
    end
  end

  # Videos published before everything the source would download or keep. Nil
  # dates mean the source wants the whole playlist, so nothing is skipped.
  # The dates are compared on every run, so widening the window reads them again.
  defp playlist_ids_to_skip(source) do
    download_date =
      case Source.effective_download_cutoff_date(source) do
        nil -> nil
        date -> Date.add(date, -@dateafter_buffer_days)
      end

    case Enum.reject([download_date, calculate_retention_based_date(source)], &is_nil/1) do
      [] ->
        []

      dates ->
        boundary = Enum.max(dates, Date)
        boundary_time = DateTime.new!(boundary, ~T[00:00:00])

        saved_ids =
          MediaQuery.new()
          |> where(^MediaQuery.for_source(source))
          |> where([mi], mi.livestream == false and mi.uploaded_at < ^boundary_time)
          |> select([mi], mi.media_id)
          |> Repo.all()

        Enum.uniq(saved_ids ++ PlaylistCheckCache.ids_published_before(source, boundary))
    end
  end

  defp build_single_video_options(%Source{collection_type: :video}), do: [:no_playlist]
  defp build_single_video_options(_source), do: []

  # Builds the --dateafter option for yt-dlp to skip videos older than a calculated
  # effective scan date. This is determined by taking the most recent of:
  # 1. A channel source's index_cutoff_date
  # 2. Today minus effective source/profile retention minus a buffer
  #
  # The buffer (3 days) accounts for upload delays and timezone differences.
  # This optimization dramatically reduces indexing time for sources with short
  # retention periods - instead of scanning thousands of old videos, we only
  # scan videos that could potentially be downloaded and retained.
  #
  # --dateafter only rejects; it does not stop the listing. On newest-first YouTube
  # channel tabs the crawl must also break at that same date (see
  # `build_index_cutoff_options/2`), otherwise yt-dlp still extracts the whole
  # catalogue just to reject every older video.
  defp build_dateafter_options(%Source{} = source) do
    effective_date = calculate_effective_scan_date(source)

    case effective_date do
      nil -> []
      date -> [dateafter: Date.to_iso8601(date, :basic)]
    end
  end

  # Calculates the effective scan date by comparing the index_cutoff_date
  # with a retention-based date (if applicable). Returns the more recent of the two,
  # since there's no point scanning videos older than either threshold.
  defp calculate_effective_scan_date(%Source{} = source) do
    # Playlists aren't ordered by upload date, so the cutoff only applies to channels
    cutoff_date = if source.collection_type == :channel, do: source.index_cutoff_date
    retention_date = calculate_retention_based_date(source)

    case {cutoff_date, retention_date} do
      {nil, nil} -> nil
      {cutoff, nil} -> cutoff
      {nil, retention} -> retention
      {cutoff, retention} -> max_date(cutoff, retention)
    end
  end

  # Add a buffer for upload delays and timezone differences. A source's explicit
  # zero disables this bound even if its profile has a retention period.
  defp calculate_retention_based_date(%Source{} = source) do
    case Source.effective_retention_period_days(source) do
      days when is_integer(days) and days > 0 -> Date.add(Date.utc_today(), -(days + @dateafter_buffer_days))
      _ -> nil
    end
  end

  defp max_date(date1, date2) do
    if Date.compare(date1, date2) == :gt, do: date1, else: date2
  end

  # Updates the source after a successful indexing run.
  #
  # We only record `last_indexed_at` here. Download cutoff dates are user-controlled
  # and should remain blank until the user explicitly sets one.
  defp update_source_after_indexing(source) do
    Sources.update_source(source, %{last_indexed_at: DateTime.utc_now()}, run_post_commit_tasks: false)

    maybe_kickoff_metadata_storage_for_missing_images(source)
  end

  defp maybe_kickoff_download_if_pending(%Source{collection_type: :video}, _media_item) do
    # Single-video indexing completes quickly and does a final pending-download sweep.
    # Skipping the early kickoff avoids racing that sweep and enqueueing a duplicate download.
    :ok
  end

  defp maybe_kickoff_download_if_pending(_source, media_item) do
    DownloadingHelpers.kickoff_download_if_pending(media_item)
  end

  # Kicks off metadata storage if source images should be downloaded but are missing.
  # This handles the case where:
  # 1. A source was created before download_source_images was enabled on the profile
  # 2. The source metadata worker failed or was interrupted
  # 3. The profile's download_source_images setting was later enabled
  defp maybe_kickoff_metadata_storage_for_missing_images(source) do
    source = Repo.preload(source, :media_profile)

    if source.media_profile.download_source_images && source_images_missing?(source) do
      Logger.info("Source #{source.id} is missing images, kicking off metadata storage")
      SourceMetadataStorageWorker.kickoff_with_task(source)
    end

    :ok
  end

  defp source_images_missing?(source) do
    is_nil(source.poster_filepath) || is_nil(source.fanart_filepath)
  end
end
