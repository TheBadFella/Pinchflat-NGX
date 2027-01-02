defmodule Pinchflat.MediaWatch.VersionRetentionPolicyTest do
  @moduledoc """
  Version retention through the real download worker, with crash points around
  the temporary rollback archive and the explicit protect and remove actions.
  """
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Downloading.DownloadStaging
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Media
  alias Pinchflat.MediaWatch
  alias Pinchflat.MediaWatch.MediaWatch, as: Watch
  alias Pinchflat.MediaWatch.MediaWatchEvent, as: Event
  alias Pinchflat.MediaWatch.OriginalArchive
  alias Pinchflat.MediaWatch.ReplacementIntent
  alias Pinchflat.Repo

  @sd [size: "320x180"]
  @hd [size: "640x360"]
  @uhd [size: "1280x720"]

  setup do
    stub(UserScriptRunnerMock, :run, fn _event, _item -> {:ok, "", 0} end)
    stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 10_000_000_000} end)
    stub(HTTPClientMock, :get, fn _url, _headers, _opts -> {:ok, ""} end)

    source = source_fixture(%{output_path_template_override: "/retention/{{ id }}.{{ ext }}"})
    media_id = "retention_#{System.unique_integer([:positive])}"
    path = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "retention/#{media_id}.mp4")
    File.mkdir_p!(Path.dirname(path))
    video!(path, @sd)

    item = media_item_fixture(%{source_id: source.id, media_id: media_id, media_filepath: path})
    File.rm_rf!(Pinchflat.Metadata.MetadataFileHelpers.metadata_directory_for(item))
    {:ok, item} = Media.update_media_item(item, %{media_downloaded_at: now_minus(1, :day)})

    profile =
      source
      |> Repo.preload(:media_profile)
      |> Map.fetch!(:media_profile)
      |> Ecto.Changeset.change(watch_window_days: 14)
      |> Repo.update!()

    on_exit(fn ->
      File.rm_rf(Path.dirname(path))
      File.rm_rf(OriginalArchive.root())
      File.rm_rf(DownloadStaging.replacement_directory())
      File.rm_rf(Pinchflat.Metadata.MetadataFileHelpers.metadata_directory_for(item))
    end)

    watch = enroll!(item, %{source | media_profile: profile})

    %{item: item, source: source, profile: profile, path: path, watch: watch, original: File.read!(path)}
  end

  describe "preserve_original" do
    test "keeps the first download", context do
      %{item: item, watch: watch, original: original} = context

      upgrade!(item, @hd)

      watch = Repo.reload!(watch)
      assert {watch.archive_state, watch.archive_kind} == {"published", "original"}
      assert saved_bytes(watch) == original
    end

    test "a source override wins over a profile that discards", context do
      %{item: item, watch: watch, source: source, profile: profile, original: original} = context
      set!(profile, :keep_best)
      set!(source, :preserve_original)

      upgrade!(item, @hd)

      assert saved_bytes(Repo.reload!(watch)) == original
    end
  end

  describe "keep_best" do
    test "removes the rollback copy after each commit and keeps watching", context do
      %{item: item, watch: watch, profile: profile, path: path} = context
      set!(profile, :keep_best)
      before = Repo.reload!(watch)

      for size <- [@hd, @uhd] do
        upgrade!(item, size)

        assert File.read!(path) == staged_bytes()
        assert_single_version(watch)
      end

      reloaded = Repo.reload!(watch)
      assert is_nil(reloaded.released_at)
      assert is_nil(reloaded.hold_reason)

      for field <- [:started_at, :ends_at, :baseline_upstream_duration_seconds, :baseline_visibility] do
        assert Map.fetch!(reloaded, field) == Map.fetch!(before, field)
      end
    end

    test "a sidecar added or dropped by a replacement does not block the next one", context do
      %{item: item, watch: watch, profile: profile} = context
      set!(profile, :keep_best)

      upgrade!(item, @hd, subtitle: "first subtitle")
      assert [["en", subtitle]] = Repo.reload!(item).subtitle_filepaths

      upgrade!(item, @uhd, subtitle: "second subtitle")
      assert File.read!(subtitle) == "second subtitle"
      assert_single_version(watch)

      upgrade!(item, size: "1920x1080")
      assert Repo.reload!(item).subtitle_filepaths == []

      upgrade!(item, size: "2560x1440")
      assert_single_version(watch)
    end

    test "a source override applies over the profile", %{item: item, watch: watch, source: source} do
      set!(source, :keep_best)

      upgrade!(item, @hd)

      assert_single_version(watch)
    end

    test "an archive that already existed survives a policy change", context do
      %{item: item, watch: watch, profile: profile, original: original} = context
      upgrade!(item, @hd)
      set!(profile, :keep_best)
      assert Repo.reload!(watch).archive_kind == "original"

      upgrade!(item, @uhd)

      watch = Repo.reload!(watch)
      assert {watch.archive_state, watch.archive_kind} == {"published", "original"}
      assert saved_bytes(watch) == original
    end
  end

  describe "keep_protected" do
    setup %{profile: profile} do
      set!(profile, :keep_protected)
      :ok
    end

    test "behaves like keep_best until a version is protected", %{item: item, watch: watch} do
      upgrade!(item, @hd)

      assert_single_version(watch)
    end

    test "keeps the protected version through later replacements", context do
      %{item: item, watch: watch, path: path} = context
      upgrade!(item, @hd)
      protected = File.read!(path)

      protect!(item)

      assert Repo.reload!(watch).archive_kind == "protected"
      assert saved_bytes(Repo.reload!(watch)) == protected

      upgrade!(item, @uhd)

      assert File.read!(path) == staged_bytes()
      assert Repo.reload!(watch).archive_kind == "protected"
      assert saved_bytes(Repo.reload!(watch)) == protected
    end
  end

  describe "crashes around the temporary archive" do
    setup %{profile: profile} do
      set!(profile, :keep_best)
      :ok
    end

    test "while it is being published", %{item: item, watch: watch, path: path, original: original} do
      {:ok, _lease} = MediaWatch.prepare_replacement(item)
      assert Repo.reload!(watch).archive_kind == "temporary"

      watch |> Repo.reload!() |> Ecto.Changeset.change(archive_state: "preparing") |> Repo.update!()
      recover!(watch)

      assert File.read!(path) == original
      assert_single_version(watch)
    end

    test "before the commit starts", %{item: item, watch: watch, path: path, original: original} do
      {:ok, _lease} = MediaWatch.prepare_replacement(item)
      assert saved_bytes(Repo.reload!(watch)) == original

      recover!(watch)

      assert File.read!(path) == original
      assert_single_version(watch)
    end

    test "while the active file is being moved", %{item: item, watch: watch, path: path, original: original} do
      crash_commit(item, "new bytes", transfer: fn -> File.write!(path, "partial") end)
      assert saved_bytes(Repo.reload!(watch)) == original

      recover!(watch)

      assert File.read!(path) == original
      assert_single_version(watch)
    end

    test "before the swap", %{item: item, watch: watch, path: path, original: original} do
      crash_commit(item, "new bytes", before_swap: fn -> throw(:crash) end)

      recover!(watch)

      assert File.read!(path) == original
      assert_single_version(watch)
    end

    test "after the commit, before cleanup", %{item: item, watch: watch, path: path, original: original} do
      crash_commit(item, "new bytes", before_temporary_cleanup: fn -> throw(:crash) end)
      assert File.read!(path) == "new bytes"
      assert saved_bytes(Repo.reload!(watch)) == original

      recover!(watch)

      assert File.read!(path) == "new bytes"
      assert_single_version(watch)
    end

    test "between retiring the directory and recording it", %{item: item, watch: watch} do
      {:ok, _lease} = MediaWatch.prepare_replacement(item)
      :ok = OriginalArchive.retire(watch.id)
      assert Repo.reload!(watch).archive_state == "published"

      recover!(watch)

      assert_single_version(watch)
    end

    test "a failed deletion is retried", %{item: item, watch: watch} do
      {:ok, _lease} = MediaWatch.prepare_replacement(item)

      recover!(watch, remove_retired: fn path -> {:error, :eacces, path} end)

      assert Repo.reload!(watch).archive_state == "none"
      assert OriginalArchive.retired_watch_ids() == [watch.id]

      recover!(watch)

      assert_single_version(watch)
    end

    test "the copy is kept while the current file is missing", %{item: item, watch: watch, path: path} do
      {:ok, _lease} = MediaWatch.prepare_replacement(item)
      File.rm!(path)

      recover!(watch)

      assert Repo.reload!(watch).archive_state == "published"
      assert File.exists?(OriginalArchive.archive_directory(watch.id))
    end

    test "a rollback copy does not authorize deleting the current file", %{item: item, watch: watch} do
      {:ok, lease} = MediaWatch.prepare_replacement(item)
      MediaWatch.release_lease(lease)

      refute MediaWatch.saved_version?(Repo.reload!(watch))
      assert {:error, :watch_archive_required} = MediaWatch.allow_active_file_deletion(item)
    end
  end

  describe "a retirement that did not commit" do
    setup %{item: item, watch: watch} do
      upgrade!(item, @hd)
      %{watch: Repo.reload!(watch)}
    end

    test "a failed commit keeps the saved version usable", %{item: item, watch: watch, original: original} do
      {:ok, token, _manifest} = confirm_removal(item)

      assert_raise RuntimeError, fn ->
        MediaWatch.remove_saved_version(Repo.reload!(item), token,
          before_retire_commit: fn -> raise "commit failed" end
        )
      end

      assert Repo.reload!(watch).archive_state == "published"
      assert saved_bytes(Repo.reload!(watch)) == original
      assert OriginalArchive.retired_watch_ids() == []
      refute Repo.get_by(Event, media_watch_id: watch.id, kind: "saved_version_removed")

      {:ok, token, _manifest} = confirm_removal(item)
      assert :ok = MediaWatch.remove_saved_version(Repo.reload!(item), token)
      assert_single_version(watch)
      assert Repo.get_by(Event, media_watch_id: watch.id, kind: "saved_version_removed")
    end

    test "another watch's cleanup leaves it alone", context do
      %{item: item, watch: watch, original: original, source: source, profile: profile, path: path} = context
      {:ok, _lease} = MediaWatch.claim_lease(item.id, "remove_saved_version")
      # What another process sees until the removal commits.
      :ok = OriginalArchive.retire(watch.id)

      other = second_item!(source, profile, path)
      set!(profile, :keep_best)
      upgrade!(other, @hd)

      assert OriginalArchive.retired_watch_ids() == [watch.id]
      recover!(watch)
      assert saved_bytes(Repo.reload!(watch)) == original
    end

    test "recovery waits for the lease, then restores it", %{item: item, watch: watch, original: original} do
      {:ok, lease} = MediaWatch.claim_lease(item.id, "remove_saved_version")
      # An older copy whose deletion failed must not be the one restored.
      stale = Path.join(OriginalArchive.root(), ".retired-#{watch.id}-0-stale")
      File.mkdir_p!(stale)
      :ok = OriginalArchive.retire(watch.id, lease.generation)

      MediaWatch.recover_pending()

      assert File.dir?(stale)
      refute File.exists?(OriginalArchive.archive_directory(watch.id))

      recover!(watch)

      assert Repo.reload!(watch).archive_state == "published"
      assert saved_bytes(Repo.reload!(watch)) == original
      assert OriginalArchive.retired_watch_ids() == []
      refute Repo.get_by(Event, media_watch_id: watch.id, kind: "saved_version_removed")
    end
  end

  describe "removing the saved version" do
    setup %{item: item, watch: watch} do
      upgrade!(item, @hd)
      %{watch: Repo.reload!(watch)}
    end

    test "deletes only the saved copy and keeps the watch", context do
      %{item: item, watch: watch, path: path} = context
      current = File.read!(path)
      {:ok, token, manifest} = confirm_removal(item)
      assert Enum.any?(manifest["files"], &(&1["role"] == "media"))
      assert File.exists?(OriginalArchive.archive_directory(watch.id))

      assert :ok = MediaWatch.remove_saved_version(Repo.reload!(item), token)

      assert File.read!(path) == current
      assert_single_version(watch)
      assert is_nil(Repo.reload!(watch).released_at)
      assert Repo.get_by(Event, media_watch_id: watch.id, kind: "saved_version_removed")

      # The watch still replaces, and a removed original is not mistaken for the new copy.
      upgrade!(item, @uhd)
      assert Repo.reload!(watch).archive_kind == "previous"
      assert saved_bytes(Repo.reload!(watch)) == current
    end

    test "refuses a confirmation for a version that changed", %{item: item, watch: watch} do
      {:ok, token, _manifest} = confirm_removal(item)
      protect!(item)

      assert {:error, :stale_confirmation} = MediaWatch.remove_saved_version(Repo.reload!(item), token)
      assert File.exists?(OriginalArchive.archive_directory(watch.id))
    end

    test "is refused while the watch is on hold", %{item: item, watch: watch} do
      {:ok, token, _manifest} = confirm_removal(item)
      watch |> Ecto.Changeset.change(hold_reason: "watch change: duration") |> Repo.update!()

      assert_refused(item, watch, token, :watch_hold)
    end

    test "is refused while a replacement is in progress", %{item: item, watch: watch} do
      {:ok, token, _manifest} = confirm_removal(item)

      {:ok, _} =
        ReplacementIntent.publish(watch.id, %{
          "operation_id" => Ecto.UUID.generate(),
          "phase" => "prepared",
          "active" => [],
          "staged" => []
        })

      assert_refused(item, watch, token, :replacement_in_progress)
    end

    test "is refused while a restore is queued", %{item: item, watch: watch} do
      {:ok, token, _manifest} = confirm_removal(item)
      {:ok, restore_token} = MediaWatch.original_restore_confirmation(watch)
      {:ok, _task} = Pinchflat.MediaWatch.RestoreOriginalWorker.kickoff(item, restore_token)

      assert_refused(item, watch, token, :restore_in_progress)
    end

    test "is refused while another operation holds the watch", %{item: item, watch: watch} do
      {:ok, token, _manifest} = confirm_removal(item)
      {:ok, _lease} = MediaWatch.claim_lease(item.id, "replace")

      assert {:error, _} = MediaWatch.remove_saved_version(Repo.reload!(item), token)
      assert File.exists?(OriginalArchive.archive_directory(watch.id))
    end

    test "is refused when the current file is missing", %{item: item, watch: watch, path: path} do
      {:ok, token, _manifest} = confirm_removal(item)
      File.rm!(path)

      assert_refused(item, watch, token, :current_file_unavailable)
    end
  end

  defp second_item!(source, profile, path) do
    media_id = "retention_#{System.unique_integer([:positive])}"
    other_path = Path.join(Path.dirname(path), "#{media_id}.mp4")
    video!(other_path, @sd)
    item = media_item_fixture(%{source_id: source.id, media_id: media_id, media_filepath: other_path})
    File.rm_rf!(Pinchflat.Metadata.MetadataFileHelpers.metadata_directory_for(item))
    on_exit(fn -> File.rm_rf(Pinchflat.Metadata.MetadataFileHelpers.metadata_directory_for(item)) end)
    {:ok, item} = Media.update_media_item(item, %{media_downloaded_at: now_minus(1, :day)})
    enroll!(item, %{source | media_profile: Repo.reload!(profile)})
    item
  end

  defp assert_refused(item, watch, token, reason) do
    item = Repo.reload!(item)

    assert {:error, ^reason} = MediaWatch.remove_saved_version(item, token)
    assert {:error, ^reason} = MediaWatch.saved_version_removal_status(Repo.reload!(watch), item)
    assert File.exists?(OriginalArchive.archive_directory(watch.id))
    assert Repo.reload!(watch).archive_state == "published"
  end

  defp confirm_removal(item) do
    watch = MediaWatch.get_watch_for_media_item(item.id)
    MediaWatch.saved_version_removal_confirmation(watch, Repo.reload!(item))
  end

  defp protect!(item) do
    watch = MediaWatch.get_watch_for_media_item(item.id)
    {:ok, token} = MediaWatch.promote_current_version_confirmation(watch)
    {:ok, _watch} = MediaWatch.promote_current_version(Repo.reload!(item), token)
  end

  defp assert_single_version(watch) do
    watch = Repo.reload!(watch)
    assert {watch.archive_state, watch.original_manifest_path} == {"none", nil}
    refute File.exists?(OriginalArchive.archive_directory(watch.id))
    assert OriginalArchive.retired_watch_ids() == []
  end

  defp saved_bytes(watch) do
    {:ok, path} = OriginalArchive.file(watch, "media")
    File.read!(path)
  end

  # Runs a real commit that dies at a chosen point, as a stopped container would.
  defp crash_commit(item, contents, opts) do
    {transfer_crash, opts} = Keyword.pop(opts, :transfer)
    {:ok, lease} = MediaWatch.prepare_replacement(item)
    item = Repo.preload(Repo.reload!(item), [:metadata, source: :media_profile])
    directory = Path.join(DownloadStaging.replacement_directory(), "staged-#{Ecto.UUID.generate()}")
    staged = Path.join(directory, Path.basename(item.media_filepath))
    File.mkdir_p!(directory)
    File.write!(staged, contents)

    transfer = fn pre_images ->
      if transfer_crash do
        transfer_crash.()
        throw(:crash)
      end

      incoming = DownloadStaging.incoming_path(item.media_filepath, pre_images[item.media_filepath])
      File.rename!(staged, incoming)
      {:ok, %{"filepath" => item.media_filepath}}
    end

    assert :crash =
             catch_throw(
               MediaWatch.commit_replacement(
                 lease,
                 item,
                 %{source_map: %{staged => item.media_filepath}},
                 transfer,
                 fn _attrs -> Media.update_media_item(item, %{title: "replaced"}) end,
                 opts
               )
             )
  end

  # A restarted instance sees an expired lease.
  defp recover!(watch, opts \\ []) do
    Repo.update_all(from(w in Watch, where: w.id == ^watch.id),
      set: [lease_expires_at: DateTime.add(DateTime.utc_now(), -1, :hour)]
    )

    MediaWatch.recover_pending(opts)
  end

  defp set!(record, retention) do
    record |> Repo.reload!() |> Ecto.Changeset.change(version_retention: retention) |> Repo.update!()
  end

  defp enroll!(item, source) do
    {:ok, watch} = Pinchflat.MediaWatchFixtures.enroll_approved_watch(%{item | media_downloaded_at: nil}, source)
    now = DateTime.truncate(DateTime.utc_now(), :second)

    watch
    |> Ecto.Changeset.change(
      last_success_at: now,
      next_check_at: now,
      current_visibility: "public",
      baseline_upstream_duration_seconds: 90
    )
    |> Repo.update!()
  end

  defp upgrade!(item, size, opts \\ []) do
    mock_download(item, &video!(&1, size), opts[:subtitle])
    assert :ok = perform_job(MediaDownloadWorker, %{id: item.id, quality_upgrade?: true})
    assert File.read!(Repo.reload!(item).media_filepath) == staged_bytes()
  end

  defp mock_download(item, write, subtitle \\ nil) do
    stub(YtDlpRunnerMock, :run, fn
      _url, :download, opts, _template, _addl ->
        staged = Path.join(Path.dirname(Keyword.fetch!(opts, :output)), "#{item.media_id}.mp4")
        File.mkdir_p!(Path.dirname(staged))
        write.(staged)
        Process.put(:staged_bytes, File.read!(staged))

        subtitles =
          if subtitle do
            path = Path.join(Path.dirname(staged), "#{item.media_id}.en.srt")
            File.write!(path, subtitle)
            %{"en" => %{"filepath" => path}}
          end

        metadata =
          :media_metadata
          |> render_parsed_metadata()
          |> Map.merge(%{
            "id" => item.media_id,
            "filepath" => staged,
            "duration" => 90,
            "infojson_filename" => nil,
            "requested_subtitles" => subtitles,
            "thumbnails" => nil
          })

        {:ok, Phoenix.json_library().encode!(metadata)}

      _url, :get_downloadable_status, _opts, _template, _addl ->
        {:ok, "{}"}

      _url, :download_thumbnail, _opts, _template, _addl ->
        {:ok, ""}
    end)
  end

  defp staged_bytes, do: Process.get(:staged_bytes)

  defp video!(path, opts) do
    args =
      ["-f", "lavfi", "-i", "testsrc2=duration=2:size=#{opts[:size]}:rate=10", "-f", "lavfi", "-i", "sine=duration=2"] ++
        ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"]

    {_, 0} = System.cmd("ffmpeg", ["-y", "-v", "error"] ++ args ++ [path], stderr_to_stdout: true)
  end
end
