defmodule PinchflatWeb.MediaItems.OriginalController do
  use PinchflatWeb, :controller

  alias Pinchflat.Media
  alias Pinchflat.MediaWatch
  alias Pinchflat.MediaWatch.OriginalArchive
  alias Pinchflat.MediaWatch.RestoreOriginalWorker
  alias PinchflatWeb.MediaItems.MediaItemController
  alias PinchflatWeb.MediaItems.MediaItemHTML

  def file(conn, params) do
    {item, watch} = scoped_watch!(params)

    with true <- watch.archive_state == "published" and is_nil(watch.released_at),
         {:ok, path} <- OriginalArchive.file(watch, params["role"]) do
      conn = put_resp_header(conn, "cache-control", "private, no-store")
      filename = "#{item.title} - #{watch.archive_kind}#{Path.extname(path)}"

      if params["download"] == "true" do
        send_download(conn, {:file, path}, filename: filename)
      else
        MediaItemController.serve_file(conn, path, filename)
      end
    else
      _ -> send_resp(conn, 404, "Saved original unavailable")
    end
  end

  def confirm(conn, params) do
    {item, watch} = scoped_watch!(params)

    case MediaWatch.release_confirmation(watch) do
      {:ok, token} ->
        render(conn, :confirm, media_item: item, watch: watch, token: token)

      {:error, _} ->
        conn
        |> put_flash(:error, "Unable to end watch protection. Check the application logs for file recovery errors.")
        |> redirect(to: ~p"/sources/#{item.source_id}/media/#{item}")
    end
  end

  def release(conn, params) do
    {item, _watch} = scoped_watch!(params)

    message =
      case MediaWatch.release_watch(item, params["confirmation"]) do
        {:ok, _} ->
          {:info,
           "Watch protection ended. The saved original was deleted. Your current files and manual protection settings are unchanged."}

        {:error, {:original_deletion_pending, _}} ->
          {:error,
           "Watch protection ended. Saved original cleanup is pending. Replacement and file deletion remain blocked until cleanup completes."}

        {:error, _} ->
          {:error, "The confirmation has expired or the watch status has changed. Review the details and try again."}
      end

    {kind, text} = message
    conn |> put_flash(kind, text) |> redirect(to: ~p"/sources/#{item.source_id}/media/#{item}")
  end

  def confirm_remove(conn, params) do
    {item, watch} = scoped_watch!(params)

    case MediaWatch.saved_version_removal_confirmation(watch, item) do
      {:ok, token, manifest} ->
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> render(:confirm_remove, media_item: item, watch: watch, files: manifest["files"], token: token)

      {:error, reason} ->
        restore_redirect(conn, item, :error, MediaItemHTML.removal_refusal(reason))
    end
  end

  def remove(conn, params) do
    {item, _watch} = scoped_watch!(params)

    case MediaWatch.remove_saved_version(item, params["confirmation"]) do
      :ok ->
        restore_redirect(conn, item, :info, "Saved version removed. Watch protection remains active.")

      {:error, reason} ->
        restore_redirect(conn, item, :error, MediaItemHTML.removal_refusal(reason))
    end
  end

  def confirm_restore(conn, params) do
    {item, watch} = scoped_watch!(params)

    case MediaWatch.original_restore_confirmation(watch) do
      {:ok, token} ->
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> render(:confirm_restore, media_item: item, watch: watch, token: token)

      {:error, _reason} ->
        restore_redirect(conn, item, :error, "The saved version is unavailable for restoration.")
    end
  end

  def confirm_promote(conn, params) do
    {item, watch} = scoped_watch!(params)

    case MediaWatch.promote_current_version_confirmation(watch) do
      {:ok, token} ->
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> render(:confirm_promote, media_item: item, watch: watch, token: token)

      {:error, _reason} ->
        restore_redirect(conn, item, :error, "Unable to protect the current version right now.")
    end
  end

  def promote(conn, params) do
    {item, _watch} = scoped_watch!(params)

    case MediaWatch.promote_current_version(item, params["confirmation"]) do
      {:ok, _watch} ->
        restore_redirect(
          conn,
          item,
          :info,
          "Current version saved as the protected version. Watch protection remains active."
        )

      {:error, :lease_busy} ->
        restore_redirect(
          conn,
          item,
          :error,
          "Another watch operation is running for this video. Try again shortly."
        )

      {:error, reason} when reason in [:missing_file, :enoent] ->
        restore_redirect(
          conn,
          item,
          :error,
          "One or more active files could not be read on disk."
        )

      {:error, {:enoent, _role}} ->
        restore_redirect(
          conn,
          item,
          :error,
          "One or more active files could not be read on disk."
        )

      {:error, _reason} ->
        restore_redirect(
          conn,
          item,
          :error,
          "The confirmation has expired or the watch status has changed. Review the details and try again."
        )
    end
  end

  def restore(conn, params) do
    {item, _watch} = scoped_watch!(params)

    case RestoreOriginalWorker.kickoff(item, params["confirmation"]) do
      {:ok, _task} ->
        restore_redirect(conn, item, :info, "Restore queued. Check Activity for the result.")

      {:error, :duplicate_job} ->
        restore_redirect(conn, item, :error, "A restore is already queued for this video.")

      {:error, _reason} ->
        restore_redirect(conn, item, :error, "Unable to queue the restore. Open Watch details and try again.")
    end
  end

  defp restore_redirect(conn, item, kind, message) do
    conn |> put_flash(kind, message) |> redirect(to: ~p"/sources/#{item.source_id}/media/#{item}")
  end

  defp scoped_watch!(%{"source_id" => source_id, "media_item_id" => id}) do
    item = Media.get_media_item!(id)
    watch = MediaWatch.get_watch_for_media_item(item.id)

    if to_string(item.source_id) != source_id or is_nil(watch),
      do: raise(Ecto.NoResultsError, queryable: Pinchflat.Media.MediaItem)

    {item, watch}
  end
end
