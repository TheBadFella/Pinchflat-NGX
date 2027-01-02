defmodule PinchflatWeb.MediaItems.MediaItemController do
  use PinchflatWeb, :controller
  use OpenApiSpex.ControllerSpecs

  require Logger

  alias OpenApiSpex.Schema
  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.MediaWatch
  alias Pinchflat.MediaWatch.OriginalArchive
  alias Pinchflat.MediaWatch.VersionComparison
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Settings.YtDlpConfigFile
  alias Pinchflat.SponsorBlock.Refresh
  alias Pinchflat.SponsorBlock.RefreshWorker
  alias PinchflatWeb.Schemas
  alias PinchflatWeb.YtDlpOptionsHelpers

  tags(["Podcasts"])

  def show(conn, %{"id" => id}) do
    media_item =
      id
      |> Media.get_media_item!()
      |> Repo.preload([{:source, :media_profile}, tasks: [:job]])

    active_tab = tab_param(conn.params, ~w(media tasks), "media")
    watch = MediaWatch.get_watch_for_media_item(media_item.id)
    watch_events = (watch && MediaWatch.list_events(watch.id)) || []
    archive_summary = watch && OriginalArchive.summary(watch)

    render(conn, :show,
      media_item: media_item,
      watch: watch,
      watch_events: watch_events,
      archive_summary: archive_summary,
      saved_version?: MediaWatch.saved_version?(watch),
      removal_status: watch && MediaWatch.saved_version_removal_status(watch, media_item),
      archive_files: archive_files(watch, archive_summary),
      version_comparison: version_comparison(conn.params, media_item, watch),
      watch_policy_enabled: MediaWatch.effective_watch_window_days(media_item.source) > 0,
      sponsorblock_refresh_enabled: sponsorblock_refresh_enabled?(media_item, watch),
      active_tab: active_tab,
      tab_href: fn tab -> ~p"/sources/#{media_item.source_id}/media/#{media_item}?#{[tab: tab]}" end
    )
  end

  defp archive_files(%{archive_state: "published"}, {:ok, %{entries: entries}}), do: entries
  defp archive_files(_watch, _summary), do: []

  defp version_comparison(%{"compare" => "1"}, item, %{archive_state: "published", released_at: nil} = watch) do
    VersionComparison.compare_with_status(item, watch)
  end

  defp version_comparison(_params, _item, _watch), do: nil

  def edit(conn, %{"id" => id}) do
    media_item = Media.get_media_item!(id)
    changeset = Media.change_media_item(media_item)
    options = media_item_options(media_item)

    render_media_item_edit(conn, media_item, changeset, options)
  end

  def update(conn, %{"id" => id, "media_item" => params} = all_params) do
    media_item = Media.get_media_item!(id)
    opts = YtDlpOptionsHelpers.options_opts(all_params, :any)

    case Media.update_media_item_with_yt_dlp_options(media_item, params, opts) do
      {:ok, media_item} ->
        conn
        |> put_flash(:info, "Media Item updated successfully.")
        |> redirect(to: ~p"/sources/#{media_item.source_id}/media/#{media_item}")

      {:error, %Ecto.Changeset{} = changeset} ->
        options = submitted_media_item_options(media_item, all_params)
        render_media_item_edit(conn, media_item, changeset, options)

      {:error, %Ecto.Changeset{} = changeset, reason} ->
        options = submitted_media_item_options(media_item, all_params, reason)
        render_media_item_edit(conn, media_item, changeset, options)
    end
  end

  def delete(conn, %{"id" => id} = params) do
    prevent_download = Map.get(params, "prevent_download", false)
    media_item = Media.get_media_item!(id)

    case Media.delete_media_files(media_item, %{prevent_download: prevent_download}) do
      {:ok, _} ->
        conn
        |> put_flash(:info, "Files deleted successfully.")
        |> redirect(to: ~p"/sources/#{media_item.source_id}")

      {:error, :watch_hold} ->
        conn
        |> put_flash(
          :error,
          "Watch protection prevents deletion of the current files. Review the saved original and watch protection settings before trying again."
        )
        |> redirect(to: ~p"/sources/#{media_item.source_id}/media/#{media_item}")

      {:error, reason} ->
        Logger.warning("Media file deletion failed for item ##{media_item.id}: #{inspect(reason)}")

        conn
        |> put_flash(
          :error,
          "Some files could not be deleted. Check filesystem permissions and storage, then retry. The media record was kept."
        )
        |> redirect(to: ~p"/sources/#{media_item.source_id}/media/#{media_item}")
    end
  end

  def force_download(conn, %{"media_item_id" => id}) do
    media_item = id |> Media.get_media_item!() |> Repo.preload(:source)

    if Pinchflat.Sources.Source.archived?(media_item.source) do
      conn
      |> put_flash(:error, "Activate this archived channel before downloading from YouTube.")
      |> redirect(to: ~p"/sources/#{media_item.source_id}/media/#{media_item}")
    else
      enqueue_forced_download(conn, media_item)
    end
  end

  defp enqueue_forced_download(conn, media_item) do
    :ok =
      case MediaDownloadWorker.kickoff_with_task(media_item, %{force: true, reset_last_error: true}) do
        {:ok, _} -> :ok
        {:error, :duplicate_job} -> :ok
        err -> err
      end

    conn
    |> put_flash(:info, "Download task enqueued.")
    |> redirect(to: ~p"/sources/#{media_item.source_id}/media/#{media_item}")
  end

  def refresh_sponsorblock(conn, %{"source_id" => source_id, "media_item_id" => id}) do
    item = id |> Media.get_media_item!() |> Repo.preload(source: :media_profile)

    if to_string(item.source_id) != source_id, do: raise(Ecto.NoResultsError, queryable: MediaItem)

    outcome =
      if sponsorblock_refresh_enabled?(item, MediaWatch.get_watch_for_media_item(item.id)) do
        RefreshWorker.kickoff(item)
      else
        {:error, :refresh_unavailable}
      end

    {kind, text} =
      case outcome do
        {:ok, _task} -> {:info, "SponsorBlock refresh queued. Check Activity for the result."}
        {:error, :duplicate_job} -> {:info, "A SponsorBlock refresh is already queued for this video."}
        {:error, _reason} -> {:error, "SponsorBlock refresh is unavailable for this video."}
      end

    conn |> put_flash(kind, text) |> redirect(to: ~p"/sources/#{item.source_id}/media/#{item}")
  end

  defp sponsorblock_refresh_enabled?(item, watch) do
    not item.prevent_download and
      (is_nil(watch) or (not is_nil(watch.released_at) and watch.archive_state == "none")) and
      Refresh.configured?(item)
  end

  # See here for details on streaming files and range requests:
  # https://www.zeng.dev/post/2023-http-range-and-play-mp4-in-browser/
  #
  # Uses the UUID instead of the ID to avoid enumeration attacks
  # since streaming is a public endpoint (ie: no auth required)
  operation(:stream,
    operation_id: "MediaItems.MediaItemController.stream",
    summary: "Stream media file",
    description: """
    Streams a media file with HTTP Range request support for seeking.
    Supports partial content delivery (206) for efficient streaming.
    """,
    parameters: [
      uuid: [in: :path, description: "Media item UUID", schema: %Schema{type: :string, format: :uuid}, required: true],
      range: [
        in: :header,
        name: "Range",
        description: "Byte range for partial content (e.g., 'bytes=0-1023')",
        schema: %Schema{type: :string, example: "bytes=0-1023"}
      ]
    ],
    responses: [
      ok: {
        "Full media file",
        "video/*",
        %Schema{type: :string, format: :binary, description: "Media file data"}
      },
      partial_content: {
        "Partial content (for range requests)",
        "video/*",
        %Schema{type: :string, format: :binary, description: "Partial media file data"}
      },
      not_found: {"Media file not found", "application/json", Schemas.NotFoundResponse}
    ]
  )

  def stream(conn, %{"uuid" => uuid}) do
    media_item = Repo.get_by!(MediaItem, uuid: uuid)
    serve_file(conn, media_item.media_filepath, media_item.title)
  end

  @doc false
  def serve_file(conn, path, filename) do
    if is_binary(path) and File.regular?(path) do
      file_size = File.stat!(path).size
      mime_type = MIME.from_path(path)

      case parse_range(conn, file_size) do
        {:ok, {start_pos, end_pos}} ->
          length = end_pos - start_pos + 1

          conn
          |> put_resp_content_type(mime_type)
          |> put_resp_header("accept-ranges", "bytes")
          |> put_resp_header("content-range", "bytes #{start_pos}-#{end_pos}/#{file_size}")
          |> put_resp_header("content-length", to_string(length))
          |> put_resp_header(
            "content-disposition",
            "inline; filename*=UTF-8''#{URI.encode(filename, &URI.char_unreserved?/1)}"
          )
          |> send_file(206, path, start_pos, length)

        {:error, :invalid_range} ->
          conn
          |> put_resp_content_type(mime_type)
          |> put_resp_header("accept-ranges", "bytes")
          |> put_resp_header("content-length", to_string(file_size))
          |> put_resp_header(
            "content-disposition",
            "inline; filename*=UTF-8''#{URI.encode(filename, &URI.char_unreserved?/1)}"
          )
          |> send_file(200, path)

        {:error, :unsatisfiable_range} ->
          conn
          |> put_resp_header("accept-ranges", "bytes")
          |> put_resp_header("content-range", "bytes */#{file_size}")
          |> send_resp(416, "")
      end
    else
      send_resp(conn, 404, "File not found")
    end
  end

  defp parse_range(conn, file_size) do
    # We do not advertise validators, so an If-Range request must receive the full file.
    with "GET" <- conn.method,
         [] <- get_req_header(conn, "if-range"),
         [range_header] <- get_req_header(conn, "range"),
         [start_pos, end_pos] <- Regex.run(~r/^bytes=([0-9]*)-([0-9]*)$/, range_header, capture: :all_but_first) do
      validate_range(start_pos, end_pos, file_size)
    else
      _ -> {:error, :invalid_range}
    end
  end

  defp validate_range(start_pos, end_pos, file_size) do
    case {start_pos, end_pos} do
      {"", ""} ->
        {:error, :invalid_range}

      {"", suffix} ->
        suffix_range(String.to_integer(suffix), file_size)

      {start, ""} ->
        start = String.to_integer(start)
        byte_range(start, max(start, file_size - 1), file_size)

      {start, last} ->
        byte_range(String.to_integer(start), String.to_integer(last), file_size)
    end
  end

  defp suffix_range(suffix, file_size) when suffix == 0 or file_size == 0,
    do: {:error, :unsatisfiable_range}

  defp suffix_range(suffix, file_size), do: {:ok, {max(file_size - suffix, 0), file_size - 1}}

  defp byte_range(start, last, _file_size) when last < start, do: {:error, :invalid_range}
  defp byte_range(start, _last, file_size) when start >= file_size, do: {:error, :unsatisfiable_range}
  defp byte_range(start, last, file_size), do: {:ok, {start, min(last, file_size - 1)}}

  defp media_item_options(media_item) do
    YtDlpOptionsHelpers.load_assigns(:media_item, media_item.id, media_item_inherited(media_item))
  end

  defp submitted_media_item_options(media_item, params, reason \\ nil) do
    error = if reason, do: YtDlpOptionsHelpers.message(reason)

    options =
      YtDlpOptionsHelpers.submitted_assigns(
        params,
        media_item_inherited(media_item),
        %{},
        error,
        :any
      )

    if reason == :stale_conflict do
      case YtDlpConfigFile.read_scope(:media_item, media_item.id) do
        {:ok, %{version: version}} -> %{options | yt_dlp_options_version: version}
        _ -> options
      end
    else
      options
    end
  end

  defp media_item_inherited(media_item) do
    source = Repo.preload(media_item, :source).source

    %{
      base: YtDlpConfigFile.present?(),
      profile: YtDlpConfigFile.present_scope?(:profile, source.media_profile_id),
      source: YtDlpConfigFile.present_scope?(:source, source.id)
    }
  end

  defp render_media_item_edit(conn, media_item, changeset, options) do
    render(conn, :edit, [media_item: media_item, changeset: changeset] ++ Map.to_list(options))
  end

  defp tab_param(params, allowed_tabs, default_tab) do
    tab = params["tab"]

    if tab in allowed_tabs do
      tab
    else
      default_tab
    end
  end
end
