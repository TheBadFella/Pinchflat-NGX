defmodule PinchflatWeb.Api.MediaControllerTest do
  use PinchflatWeb.ConnCase

  import Mox
  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures
  import PinchflatWeb.ApiSpecHelper

  alias Pinchflat.MediaWatch
  alias Pinchflat.MediaWatch.OriginalArchive
  alias Pinchflat.Repo

  describe "GET /api/media" do
    test "returns list of media items", %{conn: conn} do
      item1 = media_item_fixture()
      item2 = media_item_fixture()

      conn = get(conn, "/api/media")
      response = json_response(conn, 200)

      ids = Enum.map(response["data"], & &1["id"])
      assert item1.id in ids
      assert item2.id in ids

      # Validate response matches OpenAPI schema
      assert_response_schema(conn, "Api.MediaController.index")
    end

    test "filters by source_id", %{conn: conn} do
      source1 = source_fixture()
      source2 = source_fixture()
      item1 = media_item_fixture(%{source_id: source1.id})
      _item2 = media_item_fixture(%{source_id: source2.id})

      conn = get(conn, "/api/media?source_id=#{source1.id}")
      response = json_response(conn, 200)

      ids = Enum.map(response["data"], & &1["id"])
      assert ids == [item1.id]

      # Validate response matches OpenAPI schema
      assert_response_schema(conn, "Api.MediaController.index")
    end

    test "respects limit param", %{conn: conn} do
      for _ <- 1..10 do
        media_item_fixture()
      end

      conn = get(conn, "/api/media?limit=5")
      response = json_response(conn, 200)

      assert length(response["data"]) == 5

      # Validate response matches OpenAPI schema
      assert_response_schema(conn, "Api.MediaController.index")
    end
  end

  describe "GET /api/media/:id" do
    test "returns media item details", %{conn: conn} do
      item = media_item_fixture()

      conn = get(conn, "/api/media/#{item.id}")
      response = json_response(conn, 200)

      assert response["id"] == item.id
      assert response["title"] == item.title

      # Validate response matches OpenAPI schema
      assert_response_schema(conn, "Api.MediaController.show")
    end

    test "returns watch state for an enrolled item", %{conn: conn} do
      profile =
        media_profile_fixture()
        |> Ecto.Changeset.change(watch_window_days: 14)
        |> Repo.update!()

      source = source_fixture(%{media_profile_id: profile.id})

      path =
        Path.join(
          Application.fetch_env!(:pinchflat, :media_directory),
          "api-watch-#{System.unique_integer([:positive])}.mp4"
        )

      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "first artifact")
      item = media_item_fixture(%{source_id: source.id, media_filepath: path})
      {:ok, watch} = MediaWatch.enroll_on_first_completion(item, Repo.preload(source, :media_profile))

      watch
      |> Ecto.Changeset.change(
        current_upstream_duration_seconds: 122,
        current_visibility: "public",
        observed_visibility: "private"
      )
      |> Repo.update!()

      conn = get(conn, "/api/media/#{item.id}")
      response = json_response(conn, 200)

      assert response["watch"]["confirmed_state"] == "unchanged"
      assert response["watch"]["saved_original_available"] == false
      assert response["watch"]["ends_at"] =~ "T"
      assert response["watch"]["current_upstream_duration_seconds"] == 122
      assert response["watch"]["current_visibility"] == "private"
      assert_response_schema(conn, "Api.MediaController.show")
    end

    test "reports a verified original, but not an edited archive and manifest", %{conn: conn} do
      {item, watch} = published_watch()
      assert json_response(get(conn, "/api/media/#{item.id}"), 200)["watch"]["saved_original_available"]

      manifest_path = OriginalArchive.manifest_path(watch.id)
      manifest = Jason.decode!(File.read!(manifest_path))
      media = Enum.find(manifest["files"], &(&1["role"] == "media"))
      File.write!(Path.join(OriginalArchive.archive_directory(watch.id), media["path"]), "edited original")

      files =
        Enum.map(manifest["files"], fn
          %{"role" => "media"} = entry ->
            %{
              entry
              | "sha256" => Base.encode16(:crypto.hash(:sha256, "edited original"), case: :lower),
                "size" => byte_size("edited original")
            }

          entry ->
            entry
        end)

      File.write!(manifest_path, Jason.encode!(%{manifest | "files" => files}))
      assert {:error, :active_file_unverifiable} = OriginalArchive.summary(watch)
      refute json_response(get(conn, "/api/media/#{item.id}"), 200)["watch"]["saved_original_available"]

      for query <- ["", "?download=true"] do
        assert get(conn, "/sources/#{item.source_id}/media/#{item.id}/original/files/media" <> query).status == 404
      end
    end

    test "does not advertise an original after release while cleanup is pending", %{conn: conn} do
      {item, watch} = published_watch()
      {:ok, token} = MediaWatch.release_confirmation(watch)
      File.write!(Path.join(OriginalArchive.archive_directory(watch.id), "unexpected"), "retain")
      assert {:error, {:original_deletion_pending, _}} = MediaWatch.release_watch(item, token)
      assert Repo.reload!(watch).released_at
      assert File.exists?(OriginalArchive.manifest_path(watch.id))
      refute json_response(get(conn, "/api/media/#{item.id}"), 200)["watch"]["saved_original_available"]

      for query <- ["", "?download=true"] do
        assert get(conn, "/sources/#{item.source_id}/media/#{item.id}/original/files/media" <> query).status == 404
      end
    end

    test "returns 404 when item does not exist", %{conn: conn} do
      assert_error_sent 404, fn ->
        get(conn, "/api/media/99999")
      end
    end
  end

  describe "GET /api/media/:id translated titles" do
    test "includes the translated title and conforms to the OpenAPI schema", %{conn: conn} do
      item = media_item_fixture(%{translated_title: "Translated Fixture Title"})

      conn = get(conn, "/api/media/#{item.id}")
      response = json_response(conn, 200)

      assert response["title"] == item.title
      assert response["translated_title"] == "Translated Fixture Title"
      assert_response_schema(conn, "Api.MediaController.show")
    end

    test "returns a null translated title for an item without one", %{conn: conn} do
      item = media_item_fixture(%{translated_title: nil})

      conn = get(conn, "/api/media/#{item.id}")
      response = json_response(conn, 200)

      assert Map.has_key?(response, "translated_title")
      assert is_nil(response["translated_title"])
      assert_response_schema(conn, "Api.MediaController.show")
    end

    test "includes translated titles in recent downloads", %{conn: conn} do
      item = media_item_fixture(%{translated_title: "Recent Translated Title", media_downloaded_at: now()})

      response = conn |> get("/api/media/recent_downloads") |> json_response(200)

      assert Enum.find(response["data"], &(&1["id"] == item.id))["translated_title"] == "Recent Translated Title"
    end

    test "lists translated titles in the media index", %{conn: conn} do
      item = media_item_fixture(%{translated_title: "Indexed Translated Title"})

      conn = get(conn, "/api/media?limit=50")
      response = json_response(conn, 200)

      assert Enum.find(response["data"], &(&1["id"] == item.id))["translated_title"] == "Indexed Translated Title"
      assert_response_schema(conn, "Api.MediaController.index")
    end
  end

  describe "DELETE /api/media/:id" do
    test "deletes media files", %{conn: conn} do
      item = media_item_fixture()

      expect(UserScriptRunnerMock, :run, fn :media_deleted, _data -> {:ok, "", 0} end)

      conn = delete(conn, "/api/media/#{item.id}")
      response = json_response(conn, 200)

      assert response["message"] == "Media files deleted successfully"

      # Validate response matches OpenAPI schema
      assert_response_schema(conn, "Api.MediaController.delete")
    end

    test "deletes with prevent_download=true", %{conn: conn} do
      item = media_item_fixture()

      expect(UserScriptRunnerMock, :run, fn :media_deleted, _data -> {:ok, "", 0} end)

      conn = delete(conn, "/api/media/#{item.id}?prevent_download=true")
      response = json_response(conn, 200)

      assert response["message"]
    end

    test "returns 404 when item does not exist", %{conn: conn} do
      assert_error_sent 404, fn ->
        delete(conn, "/api/media/99999")
      end
    end
  end

  describe "POST /api/media/:id/actions/download" do
    test "completes an age-restricted download with When Needed cookies and artwork disabled", %{conn: conn} do
      profile = media_profile_fixture(%{download_thumbnail: false})
      source = source_fixture(%{media_profile_id: profile.id, cookie_behaviour: :when_needed})
      item = media_item_fixture(%{source_id: source.id, media_filepath: nil, availability: :needs_auth})
      # Parallel CI partitions share the fixture's filepath, so use a file of our own.
      metadata = render_parsed_metadata(:media_metadata)
      path = Path.join(Path.dirname(metadata["filepath"]), "api-download-#{System.unique_integer([:positive])}.webp")
      metadata = Map.put(metadata, "filepath", path)
      on_exit(fn -> File.rm(path) end)
      stub(UserScriptRunnerMock, :run, fn _event, _data -> {:ok, "", 0} end)

      expect(YtDlpRunnerMock, :run, fn _url, :download, _opts, _template, extra ->
        refute extra[:use_cookies]
        {:error, "Sign in to confirm your age", 1}
      end)

      expect(YtDlpRunnerMock, :run, fn _url, :download, _opts, _template, extra ->
        assert extra[:use_cookies]
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "authenticated media fixture")
        {:ok, Jason.encode!(metadata)}
      end)

      expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _template, extra ->
        refute extra[:use_cookies]
        {:error, "Sign in to confirm your age", 1}
      end)

      expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, opts, _template, extra ->
        assert extra[:use_cookies]
        thumbnail = String.replace(Keyword.fetch!(opts, :output), "%(ext)s", "jpg")
        File.mkdir_p!(Path.dirname(thumbnail))
        File.write!(thumbnail, "authenticated thumbnail fixture")
        {:ok, ""}
      end)

      conn |> post("/api/media/#{item.id}/actions/download") |> json_response(200)
      [job] = all_enqueued(worker: Pinchflat.Downloading.MediaDownloadWorker, args: %{"id" => item.id})
      assert :ok = Pinchflat.Downloading.MediaDownloadWorker.perform(job)
      completed = Repo.reload!(item) |> Repo.preload(:metadata)
      assert completed.media_downloaded_at
      assert completed.media_filepath == path
      assert File.read!(path) == "authenticated media fixture"
      assert File.read!(completed.metadata.thumbnail_filepath) == "authenticated thumbnail fixture"
      assert completed.media_size_bytes == byte_size("authenticated media fixture")
    end

    test "a live stream waits and then saves its archive with artwork disabled", %{conn: conn} do
      profile = media_profile_fixture(%{download_thumbnail: false})
      source = source_fixture(%{media_profile_id: profile.id})
      item = media_item_fixture(%{source_id: source.id, media_filepath: nil, livestream: true})
      path = Path.join([System.tmp_dir!(), "test", "Pinchflat Example Video-ABC123.mkv"])
      metadata = render_parsed_metadata(:media_metadata) |> Map.put("filepath", path)
      on_exit(fn -> File.rm(path) end)
      stub(UserScriptRunnerMock, :run, fn _event, _data -> {:ok, "", 0} end)

      for status <- ["is_live", "was_live"] do
        expect(YtDlpRunnerMock, :run, fn _url, :get_downloadable_status, _opts, _template, _extra ->
          {:ok, Jason.encode!(%{"live_status" => status})}
        end)
      end

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download_thumbnail, _opts, _template, _extra ->
          {:ok, ""}

        _url, :download, _opts, _template, _extra ->
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, "archive")
          {:ok, Jason.encode!(metadata)}
      end)

      conn |> post("/api/media/#{item.id}/actions/download") |> json_response(200)
      [job] = all_enqueued(worker: Pinchflat.Downloading.MediaDownloadWorker, args: %{"id" => item.id})
      assert {:snooze, 1800} = Pinchflat.Downloading.MediaDownloadWorker.perform(job)
      refute Repo.reload!(item).prevent_download
      assert :ok = Pinchflat.Downloading.MediaDownloadWorker.perform(job)
      completed = Repo.reload!(item)
      assert completed.media_downloaded_at
      assert completed.media_filepath == path
      assert File.read!(path) == "archive"
    end

    test "completes a download larger than 2 GiB with artwork disabled", %{conn: conn} do
      profile = media_profile_fixture(%{download_thumbnail: false})
      source = source_fixture(%{media_profile_id: profile.id})
      item = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      path = Path.join([System.tmp_dir!(), "test", "Pinchflat Example Video-ABC123.mkv"])
      metadata = render_parsed_metadata(:media_metadata) |> Map.put("filepath", path)
      size = 3_650_722_202
      on_exit(fn -> File.rm(path) end)

      stub(UserScriptRunnerMock, :run, fn _event, _data -> {:ok, "", 0} end)

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download_thumbnail, _opts, _template, _extra ->
          {:ok, ""}

        _url, :download, _opts, _template, _extra ->
          File.mkdir_p!(Path.dirname(path))

          File.open!(path, [:write, :binary], fn file ->
            {:ok, _} = :file.position(file, size - 1)
            :ok = IO.binwrite(file, <<0>>)
          end)

          {:ok, Jason.encode!(metadata)}
      end)

      conn |> post("/api/media/#{item.id}/actions/download") |> json_response(200)
      [job] = all_enqueued(worker: Pinchflat.Downloading.MediaDownloadWorker, args: %{"id" => item.id})
      assert :ok = Pinchflat.Downloading.MediaDownloadWorker.perform(job)
      completed = Repo.reload!(item)
      assert completed.media_size_bytes == size
      assert completed.media_filepath == path
      assert completed.media_downloaded_at
      assert File.stat!(path).size == size
      assert Pinchflat.Sources.tab_counts(source).library_bytes == size
      stats = build_conn() |> get("/api/stats") |> json_response(200)
      assert stats["total_download_size_bytes"] == size
    end

    test "C16: queued download with artwork disabled, failed attempt, settings edit, and retry", %{conn: conn} do
      on_exit(fn ->
        Pinchflat.Settings.set(video_codec_preference: "avc")
        Pinchflat.Settings.set(audio_codec_preference: "m4a")
      end)

      # 1. Setup initial codec preferences and media with artwork disabled
      Pinchflat.Settings.set(video_codec_preference: "vp9,avc")
      Pinchflat.Settings.set(audio_codec_preference: "opus,m4a")

      profile = media_profile_fixture(%{download_thumbnail: false, preferred_resolution: :"1080p"})
      source = source_fixture(%{media_profile_id: profile.id})
      item = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      path = Path.join([System.tmp_dir!(), "test_c16", "Pinchflat_C16_Video.mp4"])
      on_exit(fn -> File.rm_rf(Path.dirname(path)) end)
      metadata = render_parsed_metadata(:media_metadata) |> Map.put("filepath", path)

      # 2. Queue download through real API entry point
      conn |> post("/api/media/#{item.id}/actions/download") |> json_response(200)
      [job] = all_enqueued(worker: Pinchflat.Downloading.MediaDownloadWorker, args: %{"id" => item.id})

      # 3. First attempt fails: verify initial preferences reach attempt 1
      expect(UserScriptRunnerMock, :run, 1, fn :media_pre_download, data ->
        assert data.id == item.id
        {:ok, "", 0}
      end)

      expect(YtDlpRunnerMock, :run, fn _url, :download, opts, _template, _extra ->
        assert Keyword.get(opts, :use_postprocessor) == "CodecOrder:when=pre_process;video=vp9,avc;audio=opus,m4a"
        assert Keyword.get(opts, :format_sort) == "res:1080"
        {:error, "HTTP Error 503: Service Unavailable", 1}
      end)

      # Thumbnail runner must NOT be called since artwork is disabled

      assert {:error, :download_failed} = Pinchflat.Downloading.MediaDownloadWorker.perform(job)

      item_after_fail = Repo.reload!(item)
      refute item_after_fail.media_downloaded_at
      refute item_after_fail.media_filepath
      assert item_after_fail.prevent_download == false
      assert item_after_fail.error_type == :transient
      assert item_after_fail.last_error == "HTTP Error 503: Service Unavailable"

      # 4. Change codec settings between attempts via settings controller
      settings_conn =
        put(conn, ~p"/settings", %{
          setting: %{video_codec_preference: "av1,vp9,avc", audio_codec_preference: "m4a,opus"}
        })

      assert redirected_to(settings_conn) == ~p"/settings"
      assert Pinchflat.Settings.get!(:video_codec_preference) == "av1,vp9,avc"
      assert Pinchflat.Settings.get!(:audio_codec_preference) == "m4a,opus"

      # 5. Retry download through real API entry point
      retry_conn = post(build_conn(), "/api/media/#{item.id}/actions/download")
      assert json_response(retry_conn, 200)["message"] == "Download job created"

      [retry_job] =
        all_enqueued(worker: Pinchflat.Downloading.MediaDownloadWorker, args: %{"id" => item.id})
        |> Enum.filter(&(&1.id != job.id))

      # 6. Expect retry attempt to use the NEW codec preferences at the attempt boundary
      expect(UserScriptRunnerMock, :run, 1, fn :media_pre_download, data ->
        assert data.id == item.id
        {:ok, "", 0}
      end)

      expect(YtDlpRunnerMock, :run, fn _url, :download, opts, _template, _extra ->
        assert Keyword.get(opts, :use_postprocessor) ==
                 "CodecOrder:when=pre_process;video=av1,vp9,avc;audio=m4a,opus"

        assert Keyword.get(opts, :format_sort) == "res:1080"
        refute Keyword.get(opts, :write_thumbnail)

        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "c16 completed download payload")
        {:ok, Jason.encode!(metadata)}
      end)

      expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _template, _extra ->
        {:ok, ""}
      end)

      # User script runner must be invoked exactly once across the entire journey (no duplicate publication)
      expect(UserScriptRunnerMock, :run, 1, fn :media_downloaded, data ->
        assert data.id == item.id
        {:ok, "", 0}
      end)

      assert :ok = Pinchflat.Downloading.MediaDownloadWorker.perform(retry_job)

      # 7. Verify completed state, persisted path, size, and absence of staging damage
      completed = Repo.reload!(item) |> Repo.preload(:metadata)
      assert completed.media_downloaded_at != nil
      assert completed.media_filepath == path
      assert File.read!(path) == "c16 completed download payload"
      assert completed.media_size_bytes == byte_size("c16 completed download payload")
      assert completed.prevent_download == false
      assert is_nil(completed.download_prevented_reason)
      assert is_nil(completed.error_type)
      assert is_nil(completed.thumbnail_filepath)
      assert completed.metadata.thumbnail_filepath != nil

      # Verify destination directory has only the final output file (no duplicate or damaged artifacts)
      assert File.ls!(Path.dirname(path)) == ["Pinchflat_C16_Video.mp4"]
    end

    test "reports an already queued download without claiming another job was created", %{conn: conn} do
      item = media_item_fixture()
      post(conn, "/api/media/#{item.id}/actions/download")
      [job] = all_enqueued(worker: Pinchflat.Downloading.MediaDownloadWorker)
      Repo.update!(Ecto.Changeset.change(job, state: "executing"))
      response = post(build_conn(), "/api/media/#{item.id}/actions/download")
      assert json_response(response, 200)["message"] == "Already queued."
      assert Repo.aggregate(Oban.Job, :count) == 1
    end

    test "triggers download job", %{conn: conn} do
      item = media_item_fixture()

      conn = post(conn, "/api/media/#{item.id}/actions/download")
      response = json_response(conn, 200)

      assert response["message"] == "Download job created"

      # Validate response matches OpenAPI schema
      assert_response_schema(conn, "Api.MediaController.download")
    end

    test "returns 404 when item does not exist", %{conn: conn} do
      assert_error_sent 404, fn ->
        post(conn, "/api/media/99999/actions/download")
      end
    end
  end

  describe "GET /api/media/recent_downloads" do
    test "returns only downloaded media items", %{conn: conn} do
      downloaded = media_item_fixture(%{media_downloaded_at: DateTime.utc_now()})
      _not_downloaded = media_item_fixture(%{media_downloaded_at: nil})

      conn = get(conn, "/api/media/recent_downloads")
      response = json_response(conn, 200)

      ids = Enum.map(response["data"], & &1["id"])
      assert downloaded.id in ids
      assert length(response["data"]) == 1

      # Validate response matches OpenAPI schema
      assert_response_schema(conn, "Api.MediaController.recent_downloads")
    end

    test "returns items ordered by media_downloaded_at descending", %{conn: conn} do
      older = media_item_fixture(%{media_downloaded_at: ~U[2024-01-01 00:00:00Z]})
      newer = media_item_fixture(%{media_downloaded_at: ~U[2024-06-01 00:00:00Z]})

      conn = get(conn, "/api/media/recent_downloads")
      response = json_response(conn, 200)

      ids = Enum.map(response["data"], & &1["id"])
      assert ids == [newer.id, older.id]
    end

    test "default limit is 50", %{conn: conn} do
      for _ <- 1..55 do
        media_item_fixture(%{media_downloaded_at: DateTime.utc_now()})
      end

      conn = get(conn, "/api/media/recent_downloads")
      response = json_response(conn, 200)

      assert length(response["data"]) == 50
    end

    test "respects custom limit param", %{conn: conn} do
      for _ <- 1..10 do
        media_item_fixture(%{media_downloaded_at: DateTime.utc_now()})
      end

      conn = get(conn, "/api/media/recent_downloads?limit=5")
      response = json_response(conn, 200)

      assert length(response["data"]) == 5
    end

    test "clamps limit to minimum of 1", %{conn: conn} do
      media_item_fixture(%{media_downloaded_at: DateTime.utc_now()})
      media_item_fixture(%{media_downloaded_at: DateTime.utc_now()})

      conn = get(conn, "/api/media/recent_downloads?limit=0")
      response = json_response(conn, 200)

      assert length(response["data"]) == 1
    end

    test "clamps limit to maximum of 500", %{conn: conn} do
      for _ <- 1..5 do
        media_item_fixture(%{media_downloaded_at: DateTime.utc_now()})
      end

      conn = get(conn, "/api/media/recent_downloads?limit=9999")
      response = json_response(conn, 200)

      assert length(response["data"]) == 5
    end

    test "returns expected fields for each item", %{conn: conn} do
      media_item_fixture(%{media_downloaded_at: DateTime.utc_now(), availability: :public})

      conn = get(conn, "/api/media/recent_downloads")
      response = json_response(conn, 200)

      item = hd(response["data"])
      assert Map.has_key?(item, "id")
      assert Map.has_key?(item, "uuid")
      assert Map.has_key?(item, "title")
      assert Map.has_key?(item, "media_id")
      assert item["availability"] == "public"
      assert Map.has_key?(item, "source_id")
      assert Map.has_key?(item, "uploaded_at")
      assert Map.has_key?(item, "media_downloaded_at")
      assert Map.has_key?(item, "media_filepath")
      assert Map.has_key?(item, "thumbnail_filepath")
      assert Map.has_key?(item, "metadata_filepath")
      assert Map.has_key?(item, "nfo_filepath")
      assert Map.has_key?(item, "subtitle_filepaths")
    end

    test "returns empty data when no downloaded items exist", %{conn: conn} do
      _not_downloaded = media_item_fixture(%{media_downloaded_at: nil})

      conn = get(conn, "/api/media/recent_downloads")
      response = json_response(conn, 200)

      assert response["data"] == []
    end
  end

  defp published_watch do
    profile = media_profile_fixture() |> Ecto.Changeset.change(watch_window_days: 14) |> Repo.update!()
    source = source_fixture(media_profile_id: profile.id)
    item = media_item_with_attachments(%{source_id: source.id})
    File.write!(item.media_filepath, "first artifact")
    {:ok, watch} = Pinchflat.MediaWatchFixtures.enroll_approved_watch(item, Repo.preload(source, :media_profile))
    {:ok, watch} = MediaWatch.archive_original(watch, Repo.preload(item, :metadata))
    on_exit(fn -> File.rm_rf(OriginalArchive.root()) end)
    {item, watch}
  end
end
