defmodule PinchflatWeb.OriginalControllerTest do
  use PinchflatWeb.ConnCase

  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Downloading.DownloadStaging
  alias Pinchflat.MediaWatch
  alias Pinchflat.MediaWatch.OriginalArchive
  alias Pinchflat.MediaWatch.Observation
  alias Pinchflat.MediaWatch.ReplacementIntent
  alias Pinchflat.MediaWatch.RestoreOriginalWorker
  alias Pinchflat.Repo

  setup do
    profile = media_profile_fixture() |> Ecto.Changeset.change(watch_window_days: 14) |> Repo.update!()
    source = source_fixture(media_profile_id: profile.id)
    item = media_item_with_attachments(%{source_id: source.id, prevent_download: true, prevent_culling: true})
    File.write!(item.media_filepath, "first artifact")
    {:ok, watch} = Pinchflat.MediaWatchFixtures.enroll_approved_watch(item, Repo.preload(source, :media_profile))
    {:ok, watch} = MediaWatch.archive_original(watch, Repo.preload(item, :metadata))
    on_exit(fn -> File.rm_rf(OriginalArchive.root()) end)
    %{item: item, watch: watch, source: source}
  end

  test "original playback supports seeking and sidecars stay inside their manifest", %{
    conn: conn,
    item: item,
    watch: watch
  } do
    conn =
      conn
      |> put_req_header("range", "bytes=0-4")
      |> get(~p"/sources/#{item.source_id}/media/#{item}/original/files/media")

    assert response(conn, 206) == "first"
    assert get_resp_header(conn, "content-range") == ["bytes 0-4/14"]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]

    assert {:ok, files} = OriginalArchive.files(watch)

    for file <- files do
      download =
        conn
        |> recycle()
        |> get(~p"/sources/#{item.source_id}/media/#{item}/original/files/#{file["role"]}?download=true")

      assert response(download, 200)
      assert [disposition] = get_resp_header(download, "content-disposition")
      assert disposition =~ "attachment"
    end

    assert {:error, _} = OriginalArchive.file(watch, "../manifest.json")
    missing = conn |> recycle() |> get(~p"/sources/#{item.source_id}/media/#{item}/original/files/not-a-role")
    assert response(missing, 404)
  end

  test "same-size archive tampering cannot be played or downloaded", %{conn: conn, item: item, watch: watch} do
    {:ok, files} = File.ls(OriginalArchive.archive_directory(watch.id))
    saved = Path.join(OriginalArchive.archive_directory(watch.id), Enum.find(files, &String.starts_with?(&1, "media.")))
    File.write!(saved, "changed bytes!")
    assert byte_size(File.read!(saved)) == byte_size("first artifact")

    for query <- ["", "?download=true"] do
      response = get(conn, "/sources/#{item.source_id}/media/#{item.id}/original/files/media" <> query)
      assert response.status == 404
    end
  end

  test "confirmed restore runs the local job and replaces the current media and sidecars", %{
    conn: conn,
    item: item,
    watch: watch
  } do
    before = approve_replaced_files(item, watch)
    route = ~p"/sources/#{item.source_id}/media/#{item}/original/restore"
    confirmation = conn |> get(route) |> html_response(200)
    [_, token] = Regex.run(~r/name="confirmation" value="([^"]+)"/, confirmation)

    assert conn |> recycle() |> post(route, %{"confirmation" => token}) |> redirected_to() ==
             ~p"/sources/#{item.source_id}/media/#{item}"

    assert_enqueued(worker: RestoreOriginalWorker, args: %{id: item.id})
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :media_fetching)
    assert File.read!(item.media_filepath) == "first artifact"
    assert File.read!(item.thumbnail_filepath) == before.thumbnail
    assert {:ok, saved} = OriginalArchive.file(Repo.reload!(watch), "media")
    assert File.read!(saved) == "first artifact"
    assert Repo.reload!(item).media_size_bytes == byte_size("first artifact")
    refute ReplacementIntent.pending?(watch.id)
  end

  test "restore rejects an expired confirmation generation before queuing", %{
    conn: conn,
    item: item,
    watch: watch
  } do
    {:ok, token} = MediaWatch.original_restore_confirmation(watch)
    {:ok, lease} = MediaWatch.claim_lease(item.id, "replace")
    MediaWatch.finish_replacement(lease)

    conn =
      post(conn, ~p"/sources/#{item.source_id}/media/#{item}/original/restore", %{"confirmation" => token})

    assert redirected_to(conn) == ~p"/sources/#{item.source_id}/media/#{item}"
    refute_enqueued(worker: RestoreOriginalWorker)
  end

  test "restore preserves the current version when a second acquisition uses one of its sidecars", %{
    conn: conn,
    item: item,
    watch: watch
  } do
    approve_replaced_files(item, watch)
    other = media_item_fixture(%{thumbnail_filepath: item.thumbnail_filepath})
    {:ok, token} = MediaWatch.original_restore_confirmation(watch)

    assert conn
           |> post(~p"/sources/#{item.source_id}/media/#{item}/original/restore", %{"confirmation" => token})
           |> redirected_to() == ~p"/sources/#{item.source_id}/media/#{item}"

    assert_enqueued(worker: RestoreOriginalWorker, args: %{id: item.id})
    assert %{cancelled: 1} = Oban.drain_queue(queue: :media_fetching)
    assert File.read!(item.media_filepath) == "current video"
    assert File.read!(Repo.reload!(other).thumbnail_filepath) == "current thumbnail"
    assert {:ok, saved} = OriginalArchive.file(Repo.reload!(watch), "media")
    assert File.read!(saved) == "first artifact"
    refute ReplacementIntent.pending?(watch.id)
  end

  test "a restore interrupted before publication leaves the current version intact", %{item: item, watch: watch} do
    _before = approve_replaced_files(item, watch)
    {:ok, token} = MediaWatch.original_restore_confirmation(Repo.reload!(watch))

    assert {:error, _} =
             MediaWatch.restore_original(item, token, before_swap: fn -> raise "simulated interruption" end)

    assert File.read!(item.media_filepath) == "current video"
    assert File.read!(item.thumbnail_filepath) == "current thumbnail"
    assert Path.wildcard(item.media_filepath <> ".pinchflat-incoming-*") == []
    refute ReplacementIntent.pending?(watch.id)
  end

  test "a failure after the first swap puts the previously active files back", %{item: item, watch: watch} do
    _before = approve_replaced_files(item, watch)
    {:ok, token} = MediaWatch.original_restore_confirmation(Repo.reload!(watch))

    fail_on_thumbnail = fn ->
      {:ok, intent} = ReplacementIntent.read(watch.id)
      [first, second | _] = intent["incoming"]
      assert first["destination"] == item.media_filepath
      assert second["destination"] == item.thumbnail_filepath
      File.mkdir!(second["backup"])

      quarantine =
        Path.join(DownloadStaging.replacement_directory(), "quarantine-#{watch.id}-#{intent["operation_id"]}")

      on_exit(fn ->
        File.rmdir(second["backup"])
        File.rm_rf!(quarantine)
      end)

      send(self(), {:restore_quarantine, quarantine})
    end

    assert {:error, {:pre_image_backup_failed, _}} =
             MediaWatch.restore_original(item, token, before_swap: fail_on_thumbnail)

    assert_received {:restore_quarantine, quarantine}
    assert [candidate] = File.ls!(quarantine)
    assert File.read!(Path.join(quarantine, candidate)) == "first artifact"
    assert File.read!(item.media_filepath) == "current video"
    assert File.read!(item.thumbnail_filepath) == "current thumbnail"
    assert {:ok, original} = OriginalArchive.file(Repo.reload!(watch), "media")
    assert File.read!(original) == "first artifact"
    assert Path.wildcard(item.media_filepath <> ".pinchflat-incoming-*") == []
    refute ReplacementIntent.pending?(watch.id)
  end

  defp approve_replaced_files(item, watch) do
    first_thumbnail = File.read!(item.thumbnail_filepath)
    File.write!(item.media_filepath, "current video")
    File.write!(item.thumbnail_filepath, "current thumbnail")
    {:ok, %{entries: entries}} = OriginalArchive.archive_entries(Repo.preload(item, :metadata))

    approved =
      entries
      |> Enum.with_index()
      |> Map.new(fn {entry, index} ->
        {:ok, %{sha256: sha256, size: size}} = ReplacementIntent.fingerprint(entry.source)

        {Integer.to_string(index), %{"role" => entry.role, "path" => entry.source, "sha256" => sha256, "size" => size}}
      end)

    watch
    |> Ecto.Changeset.change(approved_active_files: Map.put(approved, "first", watch.approved_active_files["first"]))
    |> Repo.update!()

    %{thumbnail: first_thumbnail}
  end

  test "compares actual playback files without changing either version", %{conn: conn, source: source} do
    item = media_item_with_attachments(%{source_id: source.id, prevent_download: true, prevent_culling: true})
    create_test_video(item.media_filepath, "160x90")
    original_bytes = File.read!(item.media_filepath)
    {:ok, watch} = Pinchflat.MediaWatchFixtures.enroll_approved_watch(item, Repo.preload(source, :media_profile))
    {:ok, watch} = MediaWatch.archive_original(watch, Repo.preload(item, :metadata))
    create_test_video(item.media_filepath, "320x180")
    current_bytes = File.read!(item.media_filepath)

    page = "/sources/#{item.source_id}/media/#{item.id}"
    assert conn |> get(page) |> html_response(200) =~ "Compare versions"
    html = conn |> get(page <> "?compare=1") |> html_response(200)
    assert html =~ ~s(id="watch-comparison")
    assert html =~ "320 × 180"
    assert html =~ "160 × 90"
    assert html =~ "10.0 fps"

    assert File.read!(item.media_filepath) == current_bytes
    assert {:ok, saved} = OriginalArchive.file(watch, "media")
    assert File.read!(saved) == original_bytes

    File.write!(saved, current_bytes)
    html = conn |> get(page <> "?compare=1") |> html_response(200)
    assert html =~ "Could not read the current file or verify and read the saved original"
    refute html =~ "160 × 90"
  end

  defp create_test_video(path, dimensions) do
    assert {_, 0} =
             System.cmd("ffmpeg", [
               "-v",
               "error",
               "-y",
               "-f",
               "lavfi",
               "-i",
               "testsrc2=size=#{dimensions}:rate=10",
               "-t",
               "0.2",
               "-c:v",
               "libx264",
               "-f",
               "mp4",
               path
             ])
  end

  test "coordinated archive and manifest edits cannot be listed, displayed or served", %{
    conn: conn,
    item: item,
    watch: watch
  } do
    manifest_path = OriginalArchive.manifest_path(watch.id)
    manifest = Jason.decode!(File.read!(manifest_path))
    file = Enum.find(manifest["files"], &(&1["role"] == "media"))
    saved = Path.join(OriginalArchive.archive_directory(watch.id), file["path"])
    {:ok, consent} = MediaWatch.release_confirmation(watch)
    File.write!(saved, "changed original")

    files =
      Enum.map(manifest["files"], fn
        %{"role" => "media"} = entry ->
          %{
            entry
            | "sha256" => Base.encode16(:crypto.hash(:sha256, "changed original"), case: :lower),
              "size" => byte_size("changed original")
          }

        entry ->
          entry
      end)

    File.write!(manifest_path, Jason.encode!(%{manifest | "files" => files}))

    assert {:ok, _} =
             OriginalArchive.verify_relative(OriginalArchive.relative_manifest_path(watch.id), watch_id: watch.id)

    assert {:error, :active_file_unverifiable} = MediaWatch.verify_archive(watch)
    assert {:error, :active_file_unverifiable} = OriginalArchive.summary(watch)
    assert {:error, :active_file_unverifiable} = OriginalArchive.files(watch)
    assert {:error, :archive_file_unavailable} = OriginalArchive.file(watch, "media")

    for query <- ["", "?download=true"] do
      result = get(conn, "/sources/#{item.source_id}/media/#{item.id}/original/files/media" <> query)
      assert result.status == 404
    end

    html = conn |> get(~p"/sources/#{item.source_id}/media/#{item}") |> html_response(200)
    assert html =~ "Saved original could not be verified"
    refute html =~ "Saved original protected."
    refute html =~ "Play saved original"
    assert {:error, :stale_confirmation} = MediaWatch.release_watch(item, consent)
    assert File.exists?(saved)
  end

  test "archive routes reject another source and unauthenticated access", %{conn: conn, item: item} do
    other = source_fixture()
    assert_error_sent 404, fn -> get(conn, ~p"/sources/#{other.id}/media/#{item}/original/files/media") end

    # Exercise the same browser authentication gate as the rest of the application.
    previous = for key <- [:basic_auth_username, :basic_auth_password], do: {key, Application.get_env(:pinchflat, key)}
    Application.put_env(:pinchflat, :basic_auth_username, "archive-test")
    Application.put_env(:pinchflat, :basic_auth_password, "test-only")
    on_exit(fn -> Enum.each(previous, fn {key, value} -> Application.put_env(:pinchflat, key, value) end) end)
    response = get(conn, ~p"/sources/#{item.source_id}/media/#{item}/original/files/media")
    assert response.status == 401
  end

  test "confirmation deletes only archived files and cannot be replayed", %{conn: conn, item: item, watch: watch} do
    page = get(conn, ~p"/sources/#{item.source_id}/media/#{item}/original/release")
    html = html_response(page, 200)
    assert html =~ "permanently deleted"
    assert html =~ "manual protection settings"
    {:ok, token} = MediaWatch.release_confirmation(watch)
    result = post(conn, ~p"/sources/#{item.source_id}/media/#{item}/original/release", confirmation: token)
    assert redirected_to(result) == ~p"/sources/#{item.source_id}/media/#{item}"
    refute File.exists?(OriginalArchive.archive_directory(watch.id))
    assert File.read!(item.media_filepath) == "first artifact"
    assert Repo.reload!(item).prevent_download
    assert Repo.reload!(item).prevent_culling
    refute MediaWatch.watched?(item.id)
    refute MediaWatch.replacement_blocked?(item.id)
    assert {:ok, :unwatched} = MediaWatch.prepare_replacement(item)
    assert {:error, :stale_confirmation} = MediaWatch.release_watch(item, token)
    assert {:skip, :released} = MediaWatch.observation_eligible?(Repo.reload!(watch))
  end

  test "ending protection names the saved version it will delete", %{conn: conn, item: item, watch: watch} do
    watch |> Ecto.Changeset.change(archive_kind: "protected") |> Repo.update!()

    html = conn |> get(~p"/sources/#{item.source_id}/media/#{item}/original/release") |> html_response(200)

    assert html =~ "The protected version and its associated files will be permanently deleted."
    assert html =~ "End protection and delete protected version"
    refute html =~ "saved original"
  end

  test "changed observations, active leases and tampered confirmation cannot delete an original", %{
    item: item,
    watch: watch
  } do
    {:ok, token} = MediaWatch.release_confirmation(watch)
    {:ok, lease} = MediaWatch.claim_lease(item.id, "replace")
    assert {:error, :stale_confirmation} = MediaWatch.release_watch(item, token)
    MediaWatch.release_lease(lease)

    observation = %Observation{
      backend: :yt_dlp,
      observed_at: DateTime.utc_now() |> DateTime.truncate(:second),
      availability: :public,
      duration_seconds: 120,
      livestream: false
    }

    {:ok, _} = MediaWatch.record_observation(watch, observation)
    assert {:error, :stale_confirmation} = MediaWatch.release_watch(item, token)
    assert {:error, :stale_confirmation} = MediaWatch.release_watch(item, token <> "tampered")
    assert File.exists?(OriginalArchive.manifest_path(watch.id))
  end

  test "interrupted deletion stays blocked and recovers idempotently", %{item: item, watch: watch} do
    {:ok, token} = MediaWatch.release_confirmation(watch)
    unexpected = Path.join(OriginalArchive.archive_directory(watch.id), "unexpected")
    File.write!(unexpected, "do not erase unknown files")
    assert {:error, {:original_deletion_pending, _}} = MediaWatch.release_watch(item, token)
    assert MediaWatch.watched?(item.id)
    assert MediaWatch.replacement_blocked?(item.id)
    assert {:error, :original_deletion_pending} = MediaWatch.allow_active_file_deletion(item)
    assert File.exists?(OriginalArchive.manifest_path(watch.id))
    assert File.exists?(item.media_filepath)
    File.rm!(unexpected)
    MediaWatch.recover_pending()
    refute File.exists?(OriginalArchive.archive_directory(watch.id))
    refute MediaWatch.watched?(item.id)
    assert Repo.reload!(watch).operation_kind == nil
    assert MediaWatch.recover_pending() == []
  end

  test "active-file deletion cannot overlap a replacement or saved-original release", %{item: item, watch: watch} do
    {:ok, lease} = MediaWatch.claim_lease(item.id, "replace")
    assert {:error, :watch_hold} = Pinchflat.Media.delete_media_files(item)
    assert File.read!(item.media_filepath) == "first artifact"
    assert File.exists?(OriginalArchive.manifest_path(watch.id))
    MediaWatch.release_lease(lease)

    {:ok, token} = MediaWatch.release_confirmation(Repo.reload!(watch))

    assert {:ok, _} =
             MediaWatch.with_deletion_fence(item, fn fresh ->
               assert {:error, :stale_confirmation} = MediaWatch.release_watch(fresh, token)
               {:ok, fresh}
             end)

    assert {:error, :stale_confirmation} = MediaWatch.release_watch(item, token)
    assert Repo.reload!(watch).released_at == nil
  end

  test "a refused active-file deletion also invalidates older archive consent", %{item: item, watch: watch} do
    {:ok, token} = MediaWatch.release_confirmation(watch)
    File.rm!(item.media_filepath)
    File.mkdir!(item.media_filepath)
    File.write!(Path.join(item.media_filepath, "keep"), "not removable as a media file")
    assert {:error, :watch_hold} = Pinchflat.Media.delete_media_files(item)
    assert {:error, :stale_confirmation} = MediaWatch.release_watch(item, token)
    assert Repo.reload!(item).media_filepath == item.media_filepath
    assert File.exists?(OriginalArchive.manifest_path(watch.id))
    assert Repo.reload!(watch).released_at == nil
  end

  test "expired confirmation and consent for a different media item are rejected", %{item: item, watch: watch} do
    {:ok, token} = MediaWatch.release_confirmation(watch)
    {:ok, data} = Phoenix.Token.verify(PinchflatWeb.Endpoint, "end-media-watch", token)

    expired =
      Phoenix.Token.sign(PinchflatWeb.Endpoint, "end-media-watch", data, signed_at: System.system_time(:second) - 601)

    assert {:error, :stale_confirmation} = MediaWatch.release_watch(item, expired)
    other = media_item_with_attachments()
    assert {:error, :stale_confirmation} = MediaWatch.release_watch(other, token)
    assert File.exists?(OriginalArchive.manifest_path(watch.id))
  end

  test "recovery refuses a manifest changed after deletion was approved", %{item: item, watch: watch} do
    {:ok, token} = MediaWatch.release_confirmation(watch)
    unexpected = Path.join(OriginalArchive.archive_directory(watch.id), "unexpected")
    File.write!(unexpected, "retain unknown file")
    assert {:error, {:original_deletion_pending, _}} = MediaWatch.release_watch(item, token)
    File.write!(OriginalArchive.manifest_path(watch.id), " ", [:append])
    MediaWatch.recover_pending()
    assert File.exists?(unexpected)
    assert Repo.reload!(watch).operation_kind == "delete_original"
    assert MediaWatch.replacement_blocked?(item.id)
  end

  test "ending a watch with no saved archive keeps the active files", %{item: item, watch: watch} do
    # A first suspicion can arrive before any replacement has needed an archive.
    File.rm_rf!(OriginalArchive.archive_directory(watch.id))
    fresh = watch |> Ecto.Changeset.change(archive_state: "none", original_manifest_path: nil) |> Repo.update!()
    {:ok, token} = MediaWatch.release_confirmation(fresh)
    assert {:ok, _} = MediaWatch.release_watch(item, token)
    assert File.exists?(item.media_filepath)
    assert {:error, :watch_released} = MediaWatch.archive_original(watch, item)
  end

  test "source and profile deletion stay visible until their watches are explicitly released", %{
    conn: conn,
    item: item,
    watch: watch,
    source: source
  } do
    profile = Pinchflat.Profiles.get_media_profile!(source.media_profile_id)
    source_response = delete(conn, ~p"/sources/#{source}")
    assert redirected_to(source_response) == ~p"/sources/#{source}"
    assert Repo.reload!(source).marked_for_deletion_at == nil
    profile_response = delete(recycle(conn), ~p"/media_profiles/#{profile}")
    assert redirected_to(profile_response) == ~p"/media_profiles/#{profile}"
    assert Repo.reload!(profile).marked_for_deletion_at == nil
    assert MediaWatch.deletion_blocked?(source)
    assert MediaWatch.deletion_blocked?(profile)
    {:ok, token} = MediaWatch.release_confirmation(watch)
    {:ok, _} = MediaWatch.release_watch(item, token)
    refute MediaWatch.deletion_blocked?(source)
    refute MediaWatch.deletion_blocked?(profile)
    assert {:ok, _} = Pinchflat.Profiles.delete_media_profile(profile)
  end

  test "filesystem failures reach the browser and API without clearing media paths", %{conn: conn} do
    item = media_item_with_attachments()
    File.rm!(item.media_filepath)
    File.mkdir!(item.media_filepath)
    File.write!(Path.join(item.media_filepath, "keep"), "not a media file")
    browser = delete(conn, ~p"/sources/#{item.source_id}/media/#{item}")
    assert redirected_to(browser) == ~p"/sources/#{item.source_id}/media/#{item}"
    assert Phoenix.Flash.get(browser.assigns.flash, :error) =~ "could not be deleted"
    api = delete(recycle(conn), "/api/media/#{item.id}")
    assert json_response(api, 500)["message"] =~ "could not be deleted"
    assert Repo.reload!(item).media_filepath == item.media_filepath
    assert Repo.reload!(item).culled_at == nil
  end

  test "promoting current version with sidecars preserves sidecar paths and allows restore", %{
    item: item,
    watch: watch
  } do
    File.write!(item.media_filepath, "updated artifact")
    {:ok, token} = MediaWatch.promote_current_version_confirmation(watch)
    assert {:ok, updated_watch} = MediaWatch.promote_current_version(Repo.preload(item, :metadata), token)
    assert Repo.reload!(updated_watch).lease_owner == nil

    approved_entries =
      updated_watch.approved_active_files
      |> Map.delete("first")
      |> Map.values()

    assert length(approved_entries) > 1
    media_entry = Enum.find(approved_entries, &(&1["role"] == "media"))
    sidecar_entries = Enum.reject(approved_entries, &(&1["role"] == "media"))
    assert media_entry["path"] == Path.expand(item.media_filepath)
    assert Enum.all?(sidecar_entries, &(&1["path"] != Path.expand(item.media_filepath)))

    {:ok, restore_token} = MediaWatch.original_restore_confirmation(updated_watch)
    assert {:ok, _restored} = MediaWatch.restore_original(item, restore_token)
  end

  test "promoting without confirmation redirects with an error flash instead of crashing", %{
    conn: conn,
    item: item
  } do
    conn = post(conn, ~p"/sources/#{item.source_id}/media/#{item}/original/promote", %{})
    assert redirected_to(conn) == ~p"/sources/#{item.source_id}/media/#{item}"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "confirmation has expired"
  end

  test "a missing current file is not described as an identical copy", %{conn: conn, item: item} do
    File.rm!(item.media_filepath)

    html = conn |> get(~p"/sources/#{item.source_id}/media/#{item}") |> html_response(200)

    assert html =~ "The current file is missing or unreadable. Only the saved copy can be verified."
    refute html =~ "Identical copies"
  end

  test "removing the saved version is a confirmed POST and GET never deletes", %{conn: conn, item: item, watch: watch} do
    page = ~p"/sources/#{item.source_id}/media/#{item}"
    route = ~p"/sources/#{item.source_id}/media/#{item}/original/remove"
    directory = OriginalArchive.archive_directory(watch.id)

    html = conn |> get(page) |> html_response(200)
    assert html =~ "Identical copies"
    assert html =~ "Remove saved version"

    html = conn |> get(route) |> html_response(200)
    assert html =~ "can no longer be restored"
    assert html =~ "Total size"
    assert html =~ "media.mp4"
    assert File.exists?(directory)

    [_, token] = Regex.run(~r/name="confirmation" value="([^"]+)"/, html)
    refused = post(conn, route, confirmation: token <> "x")
    assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "confirmation has expired"
    assert File.exists?(directory)

    removed = post(conn, route, confirmation: token)
    assert redirected_to(removed) == page
    assert Phoenix.Flash.get(removed.assigns.flash, :info) =~ "Saved version removed"
    refute File.exists?(directory)
    assert File.read!(item.media_filepath) == "first artifact"

    html = conn |> get(page) |> html_response(200)
    assert html =~ "Single version"
    assert html =~ "Protect current version"
    assert html =~ "Saved version removed"
    refute html =~ ~s(id="watch-saved-original")
  end

  test "a held watch shows why removal is refused", %{conn: conn, item: item, watch: watch} do
    watch |> Ecto.Changeset.change(hold_reason: "watch change: duration") |> Repo.update!()

    html = conn |> get(~p"/sources/#{item.source_id}/media/#{item}") |> html_response(200)
    assert html =~ ~s(id="saved-version-removal-refusal")
    assert html =~ "suspected or confirmed"

    refused = get(conn, ~p"/sources/#{item.source_id}/media/#{item}/original/remove")
    assert redirected_to(refused) == ~p"/sources/#{item.source_id}/media/#{item}"
    assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "suspected or confirmed"
  end

  test "protecting a version with no archive creates one", %{conn: conn, item: item, watch: watch} do
    File.rm_rf!(OriginalArchive.archive_directory(watch.id))
    watch |> Ecto.Changeset.change(archive_state: "none", original_manifest_path: nil) |> Repo.update!()
    route = ~p"/sources/#{item.source_id}/media/#{item}/original/promote"

    html = conn |> get(route) |> html_response(200)
    assert html =~ "Protect current version?"
    [_, token] = Regex.run(~r/name="confirmation" value="([^"]+)"/, html)
    post(conn, route, confirmation: token)

    assert %{archive_state: "published", archive_kind: "protected"} = Repo.reload!(watch)
    html = conn |> get(~p"/sources/#{item.source_id}/media/#{item}") |> html_response(200)
    assert html =~ "Protected version"
    assert html =~ "Restore protected version"
  end
end
