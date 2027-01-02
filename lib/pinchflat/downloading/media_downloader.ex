defmodule Pinchflat.Downloading.MediaDownloader do
  @moduledoc """
  This is the integration layer for actually downloading media.
  It takes into account the media profile's settings in order
  to download the media with the desired options.
  """

  require Logger
  import Ecto.Query, only: [from: 2]

  alias Pinchflat.Downloading.DownloadError
  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Downloading.FirstArtifact
  alias Pinchflat.Downloading.DownloadStaging
  alias Pinchflat.Downloading.ReplacementGuard
  alias Pinchflat.Downloading.WaybackRecovery
  alias Pinchflat.Library.Youtube
  alias Pinchflat.Media
  alias Pinchflat.Media.DownloadState
  alias Pinchflat.Media.FileReferences
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.MediaWatch
  alias Pinchflat.Metadata.MetadataFileHelpers
  alias Pinchflat.Metadata.MetadataParser
  alias Pinchflat.Metadata.NfoBuilder
  alias Pinchflat.Repo
  alias Pinchflat.Sources
  alias Pinchflat.Sources.Source
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.Utils.StringUtils

  alias Pinchflat.YtDlp.Media, as: YtDlpMedia
  alias Pinchflat.YtDlp.TransientMedia

  @doc """
  Downloads media for a media item, updating the media item based on the metadata
  returned by yt-dlp. Encountered errors are saved to the Media Item record. Saves
  the entire metadata response to the associated media_metadata record.

  NOTE: related methods (like the download worker) won't download if Pthe media item's source
  is set to not download media. However, I'm not enforcing that here since I need this for testing.
  This may change in the future but I'm not stressed.

  Returns {:ok, %MediaItem{}} | {:error, atom(), String.t()} | {:recovered, %MediaItem{}, String.t()}
  Active streams return {:error, :active_stream, release_timestamp} with Unix seconds or nil.
  """
  def download_for_media_item(%MediaItem{} = media_item, override_opts \\ []) do
    case attempt_download_and_update_for_media_item(media_item, override_opts) do
      {:ok, media_item} ->
        # Returns {:ok, %MediaItem{}}
        Media.update_media_item(media_item, DownloadState.transition(media_item, :success))

      {:error, guard_reason, message}
      when guard_reason in [
             :cancelled,
             :migration_hold,
             :insufficient_storage,
             :codec_plugin_unavailable,
             :upcoming,
             :active_stream,
             :post_live_processing,
             :replacement_discarded
           ] ->
        {:error, guard_reason, message}

      {:error, error_atom, message} ->
        Media.update_media_item(reload_media_item_for_last_error(media_item), %{
          last_error: persisted_last_error(media_item, message)
        })

        {:error, error_atom, message}

      {:error, %Ecto.Changeset{}} ->
        {:error, :artifact_persistence_failed, "The downloaded artifact could not be recorded; retry safely"}

      {:recovered, media_item, message} ->
        {:ok, updated_media_item} =
          Media.update_media_item(reload_media_item_for_last_error(media_item), %{
            last_error: persisted_last_error(media_item, message)
          })

        {:recovered, updated_media_item, message}
    end
  end

  # Looks complicated, but here's the key points:
  # - download_with_options runs a pre-check to see if the media item is suitable for download.
  # - If the media item fails the precheck, it returns {:error, :unsuitable_for_download, message}
  #   - However, if the precheck fails in a way that we think can be fixed by using cookies, we retry with cookies
  #     and return the result of that
  #   - A `post_live` precheck result returns {:error, :post_live_processing, message} instead: the
  #     stream ended but the recording is not ready yet, so the caller waits rather than failing the item
  # - If the precheck passes but the download fails, it normally returns {:error, :download_failed, message}
  #   - However, there are some errors we can recover from (eg: failure to communicate with SponsorBlock).
  #     In this case, we attempt the download anyway and update the media item with what details we do have.
  #     This case returns {:recovered, updated_media_item, message}
  #   - If we attempt a retry but it fails, we return {:error, :unrecoverable, message}
  # - If there is an unknown error unrelated to the above, we return {:error, :unknown, message}
  # - Finally, if there is no error, we update the media item with the parsed JSON and return {:ok, updated_media_item}
  #
  # Restated, here are the return values for each case:
  # - On success: {:ok, updated_media_item}
  # - On initial failure but successfully recovered: {:recovered, updated_media_item, message}
  # - On error: {:error, error_atom, message} where error_atom is one of:
  #   - `:unsuitable_for_download` if the media item fails the precheck
  #   - `:post_live_processing` if the stream ended but the recording is not ready yet
  #   - `:unrecoverable` if there was an initial failure and the recovery attempt failed
  #   - `:download_failed` for all other yt-dlp-related downloading errors
  #   - `:filtered` when yt-dlp intentionally skipped the media via a configured filter
  #   - `:unknown` for any other errors, including those not related to yt-dlp
  # - If we retry using cookies, all of the above return values apply. The cookie retry
  #   logic is handled transparently as far as the caller is concerned
  defp attempt_download_and_update_for_media_item(media_item, override_opts) do
    media_with_preloads = Repo.preload(media_item, [:metadata, source: :media_profile])

    with :ok <- codec_plugin_preflight(media_with_preloads) do
      output_filepath = FilesystemUtils.generate_metadata_tmpfile(:json)
      staging_opts = replacement_staging_options(media_with_preloads, override_opts)

      case DownloadStaging.prepare(media_with_preloads.id, staging_opts) do
        {:ok, staging_directory} ->
          try do
            download_override_opts =
              override_opts
              |> maybe_disambiguate_filename(media_with_preloads)
              |> maybe_add_staging_directory(staging_directory)

            result =
              download_with_client_fallback_chain(
                media_item.original_url,
                media_with_preloads,
                output_filepath,
                download_override_opts
              )

            case maybe_recover_from_wayback(result, media_with_preloads, download_override_opts) do
              {:ok, parsed_json} ->
                staging_opts =
                  if Map.has_key?(parsed_json, "pinchflat_wayback_url"),
                    do: Keyword.put(staging_opts, :require_new_destination, true),
                    else: staging_opts

                with :ok <- ReplacementGuard.check(media_with_preloads, parsed_json, override_opts) do
                  case MediaWatch.prepare_replacement(media_with_preloads) do
                    {:ok, replacement_lease} ->
                      result =
                        transfer_and_update(
                          parsed_json,
                          staging_directory,
                          staging_opts,
                          media_with_preloads,
                          replacement_lease,
                          override_opts
                        )

                      finish_replacement_lease(replacement_lease)
                      result

                    {:error, reason} ->
                      {:error, :watch_hold, watch_hold_message(reason)}
                  end
                end

              {:error, {:active_stream, timestamp}} ->
                {:error, :active_stream, timestamp}

              {:error, :upcoming} ->
                {:error, :upcoming, "Waiting for broadcast"}

              {:error, :unsuitable_for_download} ->
                message =
                  "Media item ##{media_with_preloads.id} isn't suitable for download yet. May be an active or processing live stream"

                Logger.warning(message)

                {:error, :unsuitable_for_download, message}

              {:error, :post_live_processing} ->
                message =
                  "Media item ##{media_with_preloads.id} ended its live stream but YouTube is still processing the recording"

                Logger.info(message)

                {:error, :post_live_processing, message}

              {:error, :staging_unavailable, message} ->
                {:error, :staging_unavailable, message}

              {:skipped, message} ->
                Logger.info("yt-dlp filtered out media item ##{media_with_preloads.id}: #{inspect(message)}")

                {:error, :filtered, message}

              {:error, guard_reason, guard_message}
              when guard_reason in [:cancelled, :migration_hold, :insufficient_storage, :codec_plugin_unavailable] ->
                {:error, guard_reason, guard_message}

              {:error, message, _exit_code} ->
                handle_download_error(media_with_preloads, output_filepath, staging_directory, message)

              err ->
                Logger.error("Unknown error downloading media item ##{media_with_preloads.id}: #{inspect(err)}")

                {:error, :unknown, "Unknown error: #{inspect(err)}"}
            end
          after
            if not FirstArtifact.pending?(media_with_preloads) or
                 match?({:ok, _}, FirstArtifact.recover(media_with_preloads)) do
              DownloadStaging.cleanup(staging_directory, staging_opts)
            end
          end

        {:error, reason} ->
          {:error, :staging_unavailable, staging_error_message(reason)}
      end
    end
  end

  # Two videos can render the same filename (eg: a deleted video re-uploaded under the
  # same title and date). yt-dlp would skip the download and still write the new video's
  # metadata into the old file, so the new one gets its video ID appended instead.
  # shortcut: only items with the same title are compared, to avoid an extra yt-dlp call
  # per download. Templates without the title can still collide.
  defp maybe_disambiguate_filename(override_opts, media_item) do
    title = media_item.title || ""

    other_paths =
      Repo.all(
        from(m in MediaItem,
          where: m.id != ^media_item.id and not is_nil(m.media_filepath),
          where: fragment("lower(?) = lower(?)", m.title, ^title),
          select: m.media_filepath
        )
      )

    if other_paths != [] and filename_taken?(media_item, override_opts, other_paths) do
      Keyword.put(override_opts, :disambiguate_filename, true)
    else
      override_opts
    end
  end

  defp filename_taken?(media_item, override_opts, other_paths) do
    source = media_item.source
    client = Keyword.get(override_opts, :player_client, source.player_client)
    cookie_context = [cookie_compatible?: client not in Source.cookie_incompatible_player_clients()]

    with {:ok, options} <- DownloadOptionBuilder.build(media_item),
         {:ok, predicted} <-
           Sources.with_cookie_options(source, :downloading, cookie_context, fn runner_opts ->
             YtDlpMedia.predict_filepath(
               media_item.original_url,
               Enum.filter(options, &match?({:output, _}, &1)) ++
                 DownloadOptionBuilder.build_quality_options_for(media_item) ++
                 DownloadOptionBuilder.build_youtube_options_for(media_item, client),
               runner_opts
             )
           end) do
      # The extension can change after remuxing, so compare without it
      Enum.any?(other_paths, &(Path.rootname(&1) == Path.rootname(predicted)))
    else
      # Unknown name: adding the ID is harmless, overwriting another video is not
      _ -> true
    end
  end

  defp replacement_staging_options(media_item, override_opts) do
    watched? = MediaWatch.watched?(media_item.id)

    overwriting? =
      override_opts[:overwrite_behaviour] == :force_overwrites &&
        is_binary(media_item.media_filepath) && File.regular?(media_item.media_filepath)

    first_watched_artifact? =
      not is_nil(media_item.watch_download_started_at) and is_nil(media_item.media_downloaded_at) and
        MediaWatch.effective_watch_window_days(media_item.source) > 0

    if watched? or overwriting? or first_watched_artifact? or WaybackRecovery.eligible?(media_item) or
         Youtube.downloaded_by_another_acquisition?(media_item) do
      # yt-dlp can write sidecars directly even when it preserves an existing video.
      [root: DownloadStaging.configured_directory() || DownloadStaging.replacement_directory()]
    else
      []
    end
  end

  defp maybe_recover_from_wayback({:error, message, _} = failure, item, opts) do
    if WaybackRecovery.eligible?(item) and WaybackRecovery.removed?(message) and
         item.source.media_profile.preferred_resolution != :audio and
         MediaWatch.effective_watch_window_days(item.source) == 0 do
      with :ok <- check_fallback_guards(item, opts) do
        maybe_report_progress(opts, %{progress_status: "Looking for a saved copy in the Internet Archive"})

        item |> WaybackRecovery.download(opts) |> wayback_result(failure, item.id)
      end
    else
      failure
    end
  end

  defp maybe_recover_from_wayback(result, _item, _opts), do: result

  defp wayback_result({:ok, _} = result, _original_failure, _item_id), do: result

  defp wayback_result({:error, message, code} = error, original_failure, item_id) do
    Logger.info("Internet Archive did not supply a usable copy of item ##{item_id}: #{inspect(error)}")

    if WaybackRecovery.temporarily_unavailable?(message),
      do: {:error, "Internet Archive: #{message}", code},
      else: original_failure
  end

  defp wayback_result(error, original_failure, item_id) do
    Logger.info("Internet Archive did not supply a usable copy of item ##{item_id}: #{inspect(error)}")
    original_failure
  end

  defp transfer_and_update(parsed_json, staging_directory, staging_opts, media_with_preloads, :unwatched, _opts) do
    first? =
      not is_nil(media_with_preloads.watch_download_started_at) and
        is_nil(media_with_preloads.media_downloaded_at) and
        MediaWatch.effective_watch_window_days(media_with_preloads.source) > 0

    with :ok <- check_staged_destinations(parsed_json, staging_directory, staging_opts, media_with_preloads.id),
         :ok <- prepare_first_artifact(first?, media_with_preloads, parsed_json, staging_directory),
         {:ok, transferred_json} <-
           DownloadStaging.transfer(
             parsed_json,
             staging_directory,
             Keyword.put(staging_opts, :preserve_on_failure, first?)
           ),
         :ok <- complete_first_transfer(first?, media_with_preloads, transferred_json) do
      update_media_item_from_parsed_json(media_with_preloads, transferred_json, first_artifact: true)
    else
      {:error, :shared_download_path} ->
        shared_download_path_error()

      {:error, reason} ->
        if first? do
          Logger.error("first artifact staging/transfer failed for item ##{media_with_preloads.id}: #{inspect(reason)}")
          {:error, :artifact_persistence_failed, staging_error_message(reason)}
        else
          {:error, :staging_unavailable, staging_error_message(reason)}
        end
    end
  end

  # A watched replacement moves active files only inside MediaWatch's write
  # reservation and durable intent, so a failure restores the verified original.
  defp transfer_and_update(parsed_json, staging_directory, staging_opts, media_with_preloads, lease, override_opts) do
    progress = fn attrs -> maybe_report_progress(override_opts, attrs) end

    with {:ok, plan} <- DownloadStaging.transfer_plan(parsed_json, staging_directory, staging_opts),
         {:ok, updated} <-
           MediaWatch.commit_replacement(
             lease,
             media_with_preloads,
             plan,
             fn pre_images ->
               DownloadStaging.transfer(
                 parsed_json,
                 staging_directory,
                 staging_opts
                 |> Keyword.put(:pre_images, pre_images)
                 |> Keyword.put(:lease_valid?, fn -> MediaWatch.lease_current?(lease) end)
               )
             end,
             fn prepared_attrs -> persist_prepared_attrs(media_with_preloads, prepared_attrs) end,
             progress: progress,
             prepare: fn transferred_json ->
               suffix = Map.get(transferred_json, "incoming_suffix")

               prepare_media_item_attrs(
                 media_with_preloads,
                 transferred_json,
                 if(is_binary(suffix), do: [suffix: suffix], else: [])
               )
             end
           ) do
      {:ok, updated}
    else
      {:error, :shared_download_path} ->
        shared_download_path_error()

      {:error, reason} ->
        Logger.error("watched replacement refused for item ##{media_with_preloads.id}: #{inspect(reason)}")
        {:error, :watch_hold, watch_replacement_message(reason)}
    end
  end

  defp check_staged_destinations(_parsed_json, nil, _opts, _item_id), do: :ok

  defp check_staged_destinations(parsed_json, staging_directory, opts, item_id) do
    with {:ok, %{source_map: paths}} <- DownloadStaging.transfer_plan(parsed_json, staging_directory, opts) do
      FileReferences.ensure_unshared_paths(Map.values(paths), item_id)
    end
  end

  defp shared_download_path_error do
    {:error, :shared_download_path,
     "Another library record uses a destination for this download. Set a different output path before retrying."}
  end

  defp prepare_first_artifact(false, _item, _parsed_json, _stage), do: :ok

  defp prepare_first_artifact(true, item, parsed_json, stage) when is_binary(stage) do
    with {:ok, destinations} <- DownloadStaging.destination_json(parsed_json, stage),
         {:ok, plan} <- DownloadStaging.transfer_plan(parsed_json, stage, root: Path.dirname(stage)) do
      FirstArtifact.remember(item, destinations, parsed_json["filepath"], plan.source_map, stage)
    end
  end

  defp prepare_first_artifact(true, _item, _parsed_json, _stage), do: {:error, :first_artifact_staging_required}
  defp complete_first_transfer(false, _item, _json), do: :ok
  defp complete_first_transfer(true, item, json), do: FirstArtifact.mark_transferred(item, json)

  defp finish_replacement_lease(:unwatched), do: :ok
  defp finish_replacement_lease(lease), do: MediaWatch.finish_replacement(lease)

  defp watch_hold_message(:watch_guard_unapproved),
    do: "watched originals cannot be replaced until preservation is approved"

  defp watch_hold_message(reason), do: "watched original is protected: #{inspect(reason)}"

  defp watch_replacement_message(reason) do
    "watched replacement stopped: #{inspect(reason)}"
  end

  # yt-dlp reports most scheduled broadcasts as an error with a countdown. That
  # is a wait, not a failure, so it must not reach last_error.
  defp handle_download_error(media_item, output_filepath, staging_directory, message) do
    if TransientMedia.upcoming_delay(message) do
      {:error, :upcoming, message}
    else
      Logger.error("yt-dlp download error for media item ##{media_item.id}: #{inspect(message)}")

      if String.contains?(to_string(message), recoverable_errors()) && is_nil(staging_directory) do
        attempt_recovery_from_error(media_item, output_filepath, message)
      else
        {:error, :download_failed, message}
      end
    end
  end

  defp attempt_recovery_from_error(media_with_preloads, output_filepath, error_message) do
    with {:ok, contents} <- File.read(output_filepath),
         {:ok, parsed_json} <- Phoenix.json_library().decode(contents) do
      Logger.info("""
      Recovery from yt-dlp error seems possible. Updating media item ##{media_with_preloads.id}
      with parsed JSON from partial download attempt. Full download will be re-attemted in future
      anyway
      """)

      {:ok, updated_media_item} = update_media_item_from_parsed_json(media_with_preloads, parsed_json)
      {:recovered, updated_media_item, error_message}
    else
      err ->
        Logger.error("Unable to recover error for media item ##{media_with_preloads.id}: #{inspect(err)}")

        {:error, :unrecoverable, error_message}
    end
  end

  @doc false
  def restore_first_artifact(%MediaItem{} = item, parsed_json) do
    update_media_item_from_parsed_json(Repo.preload(item, [:metadata, source: :media_profile]), parsed_json,
      first_artifact: true
    )
  end

  # Filesystem work (NFO, compressed metadata, and the thumbnail download that
  # spawns yt-dlp) runs before the replacement write transaction so a slow or
  # failing thumbnail fetch never holds the SQLite/PostgreSQL write lock.
  defp prepare_media_item_attrs(media_with_preloads, parsed_json, opts \\ []) do
    parsed_attrs =
      parsed_json
      |> MetadataParser.parse_for_media_item()
      # Keep the indexed type that selected this download's path; indexing owns classification.
      |> Map.put(:short_form_content, media_with_preloads.short_form_content)
      |> Map.merge(%{
        # The worker owns the successful completion marker, not metadata or partial recovery.
        culled_at: nil,
        nfo_filepath: determine_nfo_filepath(media_with_preloads, parsed_json, opts),
        metadata: %{
          # IDEA: might be worth kicking off a job for this since thumbnail fetching
          # could fail and I want to handle that in isolation
          metadata_filepath:
            MetadataFileHelpers.compress_and_store_metadata_for(media_with_preloads, parsed_json, opts),
          thumbnail_filepath:
            parsed_json["pinchflat_wayback_thumbnail"] ||
              MetadataFileHelpers.download_and_store_thumbnail_for(media_with_preloads, opts)
        }
      })

    {:ok, parsed_attrs}
  end

  defp update_media_item_from_parsed_json(media_with_preloads, parsed_json, opts \\ []) do
    with {:ok, parsed_attrs} <- prepare_media_item_attrs(media_with_preloads, parsed_json) do
      first_watched_artifact? =
        opts[:first_artifact] == true and not is_nil(media_with_preloads.watch_download_started_at) and
          is_nil(media_with_preloads.media_downloaded_at) and
          (FirstArtifact.pending?(media_with_preloads) or
             MediaWatch.effective_watch_window_days(media_with_preloads.source) > 0)

      if first_watched_artifact? do
        persist_first_artifact(media_with_preloads, Map.put(parsed_attrs, :watch_postprocessing_pending, true))
      else
        Media.update_media_item(media_with_preloads, parsed_attrs)
      end
    end
  end

  # The replacement commit runs this inside its short write transaction; all
  # filesystem and thumbnail work already happened in prepare_media_item_attrs/2.
  defp persist_prepared_attrs(media_with_preloads, parsed_attrs) do
    Media.update_media_item(media_with_preloads, parsed_attrs)
  end

  defp persist_first_artifact(item, attrs) do
    case Repo.transaction(fn ->
           case Media.update_media_item(item, attrs) do
             {:ok, updated} -> updated
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, updated} -> {:ok, updated}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error in [Exqlite.Error, Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("first artifact metadata write failed for item ##{item.id}: #{inspect(error)}")
      {:error, :artifact_persistence_failed, "First artifact write failed; retry from protected copy"}
  end

  defp determine_nfo_filepath(media_item, parsed_json, opts) do
    if media_item.source.media_profile.download_nfo do
      filepath = Path.rootname(parsed_json["filepath"]) <> ".nfo"

      if FileReferences.shared?(filepath, media_item_id: media_item.id) or
           (Map.has_key?(parsed_json, "pinchflat_wayback_url") and File.exists?(filepath)) do
        nil
      else
        NfoBuilder.build_and_store_for_media_item(filepath, parsed_json, opts)
      end
    else
      nil
    end
  end

  defp download_with_options(url, item_with_preloads, output_filepath, override_opts) do
    emit_progress = Keyword.has_key?(override_opts, :progress_handler)
    build_opts = Keyword.put(override_opts, :emit_progress, emit_progress)

    with :ok <- codec_plugin_preflight(item_with_preloads),
         {:ok, options} <- DownloadOptionBuilder.build(item_with_preloads, build_opts) do
      do_download_with_options(url, item_with_preloads, output_filepath, override_opts, options, emit_progress)
    else
      {:error, :codec_plugin_unavailable, message} ->
        {:error, :codec_plugin_unavailable, message}

      {:error, reason} ->
        {:error, :staging_unavailable, staging_error_message(reason)}
    end
  end

  # Ordered codec preferences depend on the bundled yt-dlp plugin. Check it before
  # any work starts so an operator gets one actionable message instead of yt-dlp's
  # raw KeyError traceback, and so nothing is staged or downloaded first.
  defp codec_plugin_preflight(media_item) do
    case Pinchflat.Downloading.QualityOptionBuilder.preflight(media_item.source.media_profile) do
      :ok -> :ok
      {:error, message} -> {:error, :codec_plugin_unavailable, message}
    end
  end

  defp do_download_with_options(url, item_with_preloads, output_filepath, override_opts, options, emit_progress) do
    source = item_with_preloads.source
    client = Keyword.get(override_opts, :player_client, source.player_client)
    force_use_cookies = Keyword.get(override_opts, :force_use_cookies, false)
    source_uses_cookies = Sources.use_cookies?(source, :downloading)
    cookie_compatible? = client not in Source.cookie_incompatible_player_clients()
    should_use_cookies = (force_use_cookies || source_uses_cookies) && cookie_compatible?
    progress_opts = if emit_progress, do: [progress_handler: Keyword.fetch!(override_opts, :progress_handler)], else: []
    cookie_context = [cookie_compatible?: cookie_compatible?, force_use_cookies: force_use_cookies]

    run_download = fn ->
      Sources.with_cookie_options(
        source,
        :downloading,
        Keyword.put(cookie_context, :base_opts, [output_filepath: output_filepath] ++ progress_opts),
        fn runner_opts ->
          download_or_retry_with_cookies(
            url,
            item_with_preloads,
            output_filepath,
            override_opts,
            options,
            runner_opts,
            should_use_cookies
          )
        end
      )
    end

    if Keyword.get(override_opts, :skip_download_precheck, false) do
      maybe_report_progress(override_opts, %{progress_percent: 0.0, progress_status: "Waiting for transfer to start"})

      run_download.()
    else
      maybe_report_progress(override_opts, %{progress_percent: 0.0, progress_status: "Prechecking media"})

      precheck_result =
        Sources.with_cookie_options(source, :downloading, cookie_context, fn precheck_opts ->
          YtDlpMedia.get_downloadable_status(
            url,
            DownloadOptionBuilder.build_youtube_options_for(item_with_preloads, client),
            precheck_opts
          )
        end)

      case {precheck_result, should_use_cookies} do
        {{:ok, :downloadable}, _} ->
          maybe_report_progress(override_opts, %{
            progress_percent: 0.0,
            progress_status: "Waiting for transfer to start"
          })

          run_download.()

        {{:ok, :upcoming}, _} ->
          {:error, :upcoming}

        {{:ok, {:live, timestamp}}, _} when item_with_preloads.livestream == true ->
          {:error, {:active_stream, timestamp}}

        {{:ok, {:live, _}}, _} ->
          {:error, :unsuitable_for_download}

        {{:ok, :post_live}, _} ->
          # The broadcast ended but the recording is still being processed. This is
          # transient by nature, so the worker can wait and recheck rather than
          # treating the item as permanently unsuitable.
          {:error, :post_live_processing}

        {{:error, message, _exit_code} = err, false} ->
          if codec_plugin_error?(message) do
            {:error, :codec_plugin_unavailable, message}
          else
            maybe_retry_with_cookies(url, item_with_preloads, output_filepath, override_opts, err)
          end

        {{:error, message, exit_code}, true} ->
          if codec_plugin_error?(message) do
            {:error, :codec_plugin_unavailable, message}
          else
            {:error, message, exit_code}
          end

        {err, _} ->
          err
      end
    end
  end

  # Cookie recovery used to live only on the precheck path. Non-livestream
  # downloads skip that precheck, so age-gate / members-only errors have to
  # be handled here after the actual download attempt as well.
  defp download_or_retry_with_cookies(
         url,
         item_with_preloads,
         output_filepath,
         override_opts,
         options,
         runner_opts,
         should_use_cookies
       ) do
    case {YtDlpMedia.download(url, options, runner_opts), should_use_cookies} do
      {{:error, message, _exit_code} = err, false} ->
        if codec_plugin_error?(message) do
          {:error, :codec_plugin_unavailable, message}
        else
          maybe_retry_with_cookies(url, item_with_preloads, output_filepath, override_opts, err)
        end

      {{:error, message, _exit_code} = err, true} ->
        if codec_plugin_error?(message) do
          {:error, :codec_plugin_unavailable, message}
        else
          err
        end

      {result, _} ->
        result
    end
  end

  defp codec_plugin_error?(message) when is_binary(message) do
    String.contains?(message, "CodecOrderPP") or
      String.contains?(message, "CodecOrder") or
      String.contains?(message, "codec-order plugin is missing") or
      String.contains?(message, "the installed yt-dlp format sorter")
  end

  defp codec_plugin_error?(_), do: false

  defp maybe_retry_with_cookies(url, item_with_preloads, output_filepath, override_opts, err) do
    {:error, message, _} = err
    source = item_with_preloads.source
    client = Keyword.get(override_opts, :player_client, source.player_client)
    cookie_compatible? = client not in Source.cookie_incompatible_player_clients()
    message_contains_cookie_error = DownloadError.cookie_recoverable?(message)

    if cookie_compatible? && Sources.use_cookies?(source, :error_recovery) && message_contains_cookie_error do
      download_with_options(
        url,
        item_with_preloads,
        output_filepath,
        Keyword.put(override_opts, :force_use_cookies, true)
      )
    else
      err
    end
  end

  defp download_with_client_fallback_chain(url, item_with_preloads, output_filepath, override_opts) do
    chain =
      if Keyword.has_key?(override_opts, :player_client) do
        [Keyword.get(override_opts, :player_client)]
      else
        Source.effective_client_chain(item_with_preloads.source)
      end

    run_client_fallback_chain(url, item_with_preloads, output_filepath, override_opts, chain)
  end

  defp run_client_fallback_chain(url, item_with_preloads, output_filepath, override_opts, [client | remaining_clients]) do
    client_opts = Keyword.put(override_opts, :player_client, client)

    File.rm(output_filepath)

    case download_with_options(url, item_with_preloads, output_filepath, client_opts) do
      {:ok, _parsed_json} = success ->
        success

      {:error, {:active_stream, _timestamp}} = err ->
        err

      {:error, :upcoming} = err ->
        err

      {:error, :unsuitable_for_download} = err ->
        err

      {:error, :post_live_processing} = err ->
        err

      {:error, :staging_unavailable, _msg} = err ->
        err

      {:error, :codec_plugin_unavailable, _msg} = err ->
        err

      {:error, message, _exit_code} = err ->
        if remaining_clients != [] and client_fallback_eligible_error?(message) do
          case check_fallback_guards(item_with_preloads, override_opts) do
            {:error, guard_reason, guard_msg} ->
              Logger.warning("Client fallback aborted for media item ##{item_with_preloads.id}: #{guard_msg}")
              {:error, guard_reason, guard_msg}

            :ok ->
              next_client = hd(remaining_clients)

              Logger.warning("""
              yt-dlp client attempt failed for media item ##{item_with_preloads.id} \
              using client #{inspect(client)}: #{inspect(message)}. \
              Falling back to next client: #{inspect(next_client)} (#{length(remaining_clients)} remaining)
              """)

              maybe_report_progress(override_opts, %{
                progress_percent: 0.0,
                progress_status:
                  "Client #{Source.player_client_label(client)} failed; retrying with #{Source.player_client_label(next_client)}"
              })

              run_client_fallback_chain(url, item_with_preloads, output_filepath, override_opts, remaining_clients)
          end
        else
          err
        end

      other ->
        other
    end
  end

  defp run_client_fallback_chain(_url, _item_with_preloads, _output_filepath, _override_opts, []) do
    {:error, "All configured player clients exhausted", 1}
  end

  defp check_fallback_guards(item_with_preloads, override_opts) do
    cond do
      media_item_cancelled_or_missing?(item_with_preloads.id, override_opts) ->
        {:error, :cancelled, "Media download cancelled or media item removed"}

      source_downloads_disabled?(item_with_preloads.source_id) ->
        {:error, :cancelled, "Source media downloads disabled or source disabled"}

      migration_hold_active?() ->
        {:error, :migration_hold, "Database migration in progress"}

      storage_low?(item_with_preloads, override_opts) ->
        {:error, :insufficient_storage, "Insufficient storage space for fallback attempt"}

      true ->
        :ok
    end
  end

  defp media_item_cancelled_or_missing?(item_id, override_opts) do
    case Repo.get(MediaItem, item_id) do
      nil -> true
      %MediaItem{culled_at: culled_at} when not is_nil(culled_at) -> true
      %MediaItem{prevent_download: true} -> true
      _ -> match?({:ok, true}, check_task_cancelled(override_opts))
    end
  end

  defp source_downloads_disabled?(source_id) do
    case Repo.get(Source, source_id) do
      nil -> true
      %Source{download_media: false} -> true
      %Source{enabled: false} -> true
      _ -> false
    end
  end

  defp check_task_cancelled(override_opts) do
    case Keyword.get(override_opts, :job_id) do
      job_id when is_integer(job_id) ->
        case Repo.get(Oban.Job, job_id) do
          nil -> {:ok, true}
          %Oban.Job{state: state} when state in ["cancelled", "discarded"] -> {:ok, true}
          _ -> {:ok, false}
        end

      _ ->
        {:ok, false}
    end
  end

  defp migration_hold_active? do
    cond do
      Code.ensure_loaded?(Pinchflat.Database.PostgresMigration) and
          apply(Pinchflat.Database.PostgresMigration, :pending?, []) ->
        true

      Code.ensure_loaded?(Pinchflat.LegacyMigration) and
          apply(Pinchflat.LegacyMigration, :legacy_migration_pending?, []) ->
        true

      true ->
        false
    end
  end

  defp storage_low?(_item_with_preloads, override_opts) do
    if Code.ensure_loaded?(Pinchflat.Downloading.SpaceProtection) do
      job_id = Keyword.get(override_opts, :job_id)

      case apply(Pinchflat.Downloading.SpaceProtection, :preflight, [job_id]) do
        :ok -> false
        {:snooze, _} -> true
        _ -> false
      end
    else
      false
    end
  end

  @doc false
  def client_fallback_eligible_error?(message) when is_binary(message) do
    msg = String.downcase(message)

    non_fallback_indicators = [
      "429",
      "too many requests",
      "rate-limit",
      "private video",
      "this video has been removed",
      "join this channel to get access",
      "members-only",
      "requires payment",
      "not made this video available in your country",
      "requested format is not available",
      "no space left on device",
      "permission denied"
    ]

    has_non_fallback? = Enum.any?(non_fallback_indicators, &String.contains?(msg, &1))

    if has_non_fallback? do
      false
    else
      fallback_indicators = [
        "http error 403",
        "403: forbidden",
        "confirm you’re not a bot",
        "confirm you're not a bot",
        "confirm your age",
        "not available on this client",
        "use --cookies",
        "sign in if you've been granted access",
        "sign in to view this video"
      ]

      Enum.any?(fallback_indicators, &String.contains?(msg, &1))
    end
  end

  def client_fallback_eligible_error?(_), do: false

  defp recoverable_errors do
    [
      "Unable to communicate with SponsorBlock"
    ]
  end

  defp maybe_report_progress(override_opts, attrs) do
    case Keyword.get(override_opts, :progress_handler) do
      nil -> :ok
      progress_handler -> progress_handler.(attrs)
    end

    :ok
  end

  defp maybe_add_staging_directory(override_opts, nil), do: override_opts

  defp maybe_add_staging_directory(override_opts, staging_directory) do
    Keyword.put(override_opts, :staging_directory, staging_directory)
  end

  defp staging_error_message(reason) do
    "Download staging is unavailable: #{inspect(reason)}"
  end

  defp persisted_last_error(media_item, message) do
    wrapped_message = StringUtils.wrap_string(message)
    previous_error = media_item.last_error

    if normalized_error(previous_error) == normalized_error(wrapped_message) && is_binary(previous_error) do
      previous_error
    else
      wrapped_message
    end
  end

  defp normalized_error(nil), do: nil

  defp normalized_error(message) do
    message
    |> to_string()
    |> String.trim()
    |> String.replace(~r/^ERROR:\s*/i, "")
    |> String.replace(~r/\s+/, " ")
    |> String.downcase()
  end

  defp reload_media_item_for_last_error(media_item) do
    Media.get_media_item!(media_item.id)
  end
end
