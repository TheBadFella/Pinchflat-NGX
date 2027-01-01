defmodule Pinchflat.Downloading.MediaDownloadWorkerTest do
  use Pinchflat.DataCase

  test "a rejected replacement preserves the previous queued task" do
    item = Pinchflat.MediaFixtures.media_item_fixture()
    assert {:ok, task} = Pinchflat.Downloading.MediaDownloadWorker.kickoff_with_task(item)

    assert {:error, _} =
             Pinchflat.Downloading.MediaDownloadWorker.kickoff_with_task(item, %{reset_last_error: true}, priority: -1)

    assert Repo.get!(Pinchflat.Tasks.Task, task.id).job_id == task.job_id
    assert Repo.get!(Oban.Job, task.job_id).state == "available"
  end

  import ExUnit.CaptureLog
  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Downloading.DownloadingHelpers
  alias Pinchflat.Media
  alias Pinchflat.Sources
  alias Pinchflat.Settings
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.Downloading.MediaDownloadWorker

  setup do
    original_level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Logger.configure(level: original_level)
    end)

    :ok
  end

  setup do
    stub(YtDlpRunnerMock, :run, fn
      _url, :get_downloadable_status, _opts, _ot, _addl -> {:ok, "{}"}
      _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
      _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
    end)

    stub(UserScriptRunnerMock, :run, fn _event_type, _data -> {:ok, "", 0} end)
    stub(HTTPClientMock, :get, fn _url, _headers, _opts -> {:ok, ""} end)

    media_item =
      %{media_filepath: nil}
      |> media_item_fixture()
      |> Repo.preload([:metadata, source: :media_profile])

    {:ok, %{media_item: media_item}}
  end

  describe "kickoff_with_task/2" do
    test "starts the worker", %{media_item: media_item} do
      assert [] = all_enqueued(worker: MediaDownloadWorker)
      assert {:ok, _} = MediaDownloadWorker.kickoff_with_task(media_item)
      assert [_] = all_enqueued(worker: MediaDownloadWorker)
    end

    test "attaches a task", %{media_item: media_item} do
      assert {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)
      assert task.media_item_id == media_item.id
    end

    test "can be called with additional job arguments", %{media_item: media_item} do
      job_args = %{"force" => true}

      assert {:ok, _} = MediaDownloadWorker.kickoff_with_task(media_item, job_args)

      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => media_item.id, "force" => true})
    end

    test "has a priority of 5 by default", %{media_item: media_item} do
      assert {:ok, _} = MediaDownloadWorker.kickoff_with_task(media_item)

      [job] = all_enqueued(worker: MediaDownloadWorker, args: %{"id" => media_item.id})

      assert job.priority == 5
    end

    test "priority can be set", %{media_item: media_item} do
      assert {:ok, _} = MediaDownloadWorker.kickoff_with_task(media_item, %{}, priority: 0)

      [job] = all_enqueued(worker: MediaDownloadWorker, args: %{"id" => media_item.id})

      assert job.priority == 0
    end
  end

  describe "perform/1" do
    setup do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_downloadable_status, _opts, _ot, _addl -> {:ok, "{}"}
        _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
        _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
      end)

      :ok
    end

    test "saves attributes to the media_item", %{media_item: media_item} do
      assert media_item.media_filepath == nil
      perform_job(MediaDownloadWorker, %{id: media_item.id})
      media_item = Repo.reload(media_item)

      assert media_item.media_filepath != nil
    end

    test "a pending acquisition does not replace an existing YouTube acquisition's sidecar", %{media_item: item} do
      original_staging = Application.get_env(:pinchflat, :download_staging_directory)
      Application.delete_env(:pinchflat, :download_staging_directory)
      on_exit(fn -> Application.put_env(:pinchflat, :download_staging_directory, original_staging) end)
      stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 1_000_000_000} end)

      {:ok, pending} = Media.update_media_item(item, %{media_id: "SharedVid01"})
      root = Application.fetch_env!(:pinchflat, :media_directory)
      relative = Path.join("shared-#{Ecto.UUID.generate()}", "episode.mp4")
      original = Path.join(root, relative)
      original_sidecar = Path.rootname(original) <> ".info.json"
      File.mkdir_p!(Path.dirname(original))
      File.write!(original, "original bytes")
      File.write!(original_sidecar, "original sidecar")
      on_exit(fn -> File.rm_rf(Path.dirname(original)) end)

      other =
        media_item_fixture(%{
          media_id: pending.media_id,
          media_filepath: original,
          metadata_filepath: original_sidecar,
          media_downloaded_at: now()
        })

      stub(YtDlpRunnerMock, :run, fn
        _url, :download, opts, _template, _addl ->
          assert :no_force_overwrites in opts
          staging_root = Pinchflat.Downloading.DownloadStaging.replacement_directory()
          output = Keyword.fetch!(Enum.filter(opts, &is_tuple/1), :output)

          destination_root =
            if String.starts_with?(output, staging_root <> "/") do
              [stage | _] = output |> Path.relative_to(staging_root) |> Path.split()
              Path.join(staging_root, stage)
            else
              root
            end

          path = Path.join(destination_root, relative)
          sidecar = Path.rootname(path) <> ".info.json"
          File.mkdir_p!(Path.dirname(path))
          unless File.exists?(path), do: File.write!(path, "downloaded bytes")
          File.write!(sidecar, "rewritten sidecar")

          metadata =
            render_parsed_metadata(:media_metadata)
            |> Map.drop(["upload_date", "timestamp", "thumbnails", "requested_subtitles"])
            |> Map.merge(%{
              "id" => pending.media_id,
              "original_url" => pending.original_url,
              "filepath" => path,
              "infojson_filename" => sidecar
            })

          {:ok, Jason.encode!(metadata)}

        _url, :download_thumbnail, _opts, _template, _addl ->
          {:ok, ""}
      end)

      result = perform_job(MediaDownloadWorker, %{id: pending.id})
      assert File.read!(original_sidecar) == "original sidecar"
      assert File.read!(original) == "original bytes"
      assert result == {:cancel, :shared_download_path}
      assert is_nil(Repo.reload!(pending).media_filepath)
      assert Repo.reload!(other).metadata_filepath == original_sidecar
    end

    @tag :tmp_dir
    test "finishes a staged episode download without overwriting its indexed date", %{
      media_item: item,
      tmp_dir: staging
    } do
      original_staging = Application.get_env(:pinchflat, :download_staging_directory)
      Application.put_env(:pinchflat, :download_staging_directory, staging)
      on_exit(fn -> Application.put_env(:pinchflat, :download_staging_directory, original_staging) end)
      stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 1_000_000_000} end)

      relative_path = "podcast-#{item.id}/episode.mp3"
      destination = Path.join(Application.fetch_env!(:pinchflat, :media_directory), relative_path)

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, opts, _template, _addl ->
          [stage] = File.ls!(staging)
          staged_home = Path.join(staging, stage)
          assert String.starts_with?(Keyword.fetch!(opts, :output), staged_home <> "/")
          staged_file = Path.join(staged_home, relative_path)
          File.mkdir_p!(Path.dirname(staged_file))
          File.write!(staged_file, "episode audio")

          metadata =
            render_parsed_metadata(:media_metadata)
            |> Map.drop(["upload_date", "timestamp", "thumbnails", "infojson_filename", "requested_subtitles"])
            |> Map.merge(%{"id" => item.media_id, "original_url" => item.original_url, "filepath" => staged_file})

          {:ok, Jason.encode!(metadata)}

        _url, :download_thumbnail, _opts, _template, _addl ->
          {:ok, ""}
      end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: item.id})
      downloaded = Repo.reload!(item)
      assert downloaded.uploaded_at == item.uploaded_at
      assert downloaded.upload_date_index == item.upload_date_index
      assert downloaded.media_filepath == destination
      assert %DateTime{} = downloaded.media_downloaded_at
      assert File.read!(destination) == "episode audio"
    end

    @tag :tmp_dir
    test "keeps the original bytes for a second acquisition after a forced download changes paths", %{
      media_item: item,
      tmp_dir: staging
    } do
      original_staging = Application.get_env(:pinchflat, :download_staging_directory)
      Application.put_env(:pinchflat, :download_staging_directory, staging)
      on_exit(fn -> Application.put_env(:pinchflat, :download_staging_directory, original_staging) end)
      stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 1_000_000_000} end)

      media_root = Application.fetch_env!(:pinchflat, :media_directory)
      relative_folder = "shared-replacement-#{Ecto.UUID.generate()}"
      old_filepath = Path.join([media_root, relative_folder, "original.mp4"])
      replacement_relative_path = Path.join(relative_folder, "replacement.mp4")
      replacement_filepath = Path.join(media_root, replacement_relative_path)
      File.mkdir_p!(Path.dirname(old_filepath))
      File.write!(old_filepath, "original video bytes")
      on_exit(fn -> File.rm_rf(Path.dirname(old_filepath)) end)

      {:ok, item} = Media.update_media_item(item, %{media_filepath: old_filepath, media_downloaded_at: now()})
      other = media_item_fixture(%{media_id: item.media_id, media_filepath: old_filepath, media_downloaded_at: now()})

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _template, _addl ->
          [stage] = File.ls!(staging)
          staged_file = Path.join([staging, stage, replacement_relative_path])
          File.mkdir_p!(Path.dirname(staged_file))
          File.write!(staged_file, "replacement video bytes")

          metadata =
            render_parsed_metadata(:media_metadata)
            |> Map.drop(["upload_date", "timestamp", "thumbnails", "infojson_filename", "requested_subtitles"])
            |> Map.merge(%{"id" => item.media_id, "original_url" => item.original_url, "filepath" => staged_file})

          {:ok, Jason.encode!(metadata)}

        _url, :download_thumbnail, _opts, _template, _addl ->
          {:ok, ""}
      end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: item.id, force: true})
      assert Repo.reload!(item).media_filepath == replacement_filepath
      assert File.read!(replacement_filepath) == "replacement video bytes"
      assert Repo.reload!(other).media_filepath == old_filepath
      assert File.read!(old_filepath) == "original video bytes"
    end

    @tag :tmp_dir
    test "blocks a forced download from overwriting another acquisition", %{
      media_item: item,
      tmp_dir: staging
    } do
      original_staging = Application.get_env(:pinchflat, :download_staging_directory)
      Application.put_env(:pinchflat, :download_staging_directory, staging)
      on_exit(fn -> Application.put_env(:pinchflat, :download_staging_directory, original_staging) end)
      stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 1_000_000_000} end)

      media_root = Application.fetch_env!(:pinchflat, :media_directory)
      relative_folder = "shared-replacement-#{Ecto.UUID.generate()}"
      old_filepath = Path.join([media_root, relative_folder, "original.mp4"])
      replacement_relative_path = Path.join(relative_folder, "original.mp4")
      File.mkdir_p!(Path.dirname(old_filepath))
      File.write!(old_filepath, "original video bytes")
      on_exit(fn -> File.rm_rf(Path.dirname(old_filepath)) end)

      {:ok, item} = Media.update_media_item(item, %{media_filepath: old_filepath, media_downloaded_at: now()})
      other = media_item_fixture(%{media_id: item.media_id, media_filepath: old_filepath, media_downloaded_at: now()})

      stub(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _template, _addl ->
          [stage] = File.ls!(staging)
          staged_file = Path.join([staging, stage, replacement_relative_path])
          File.mkdir_p!(Path.dirname(staged_file))
          File.write!(staged_file, "replacement video bytes")

          metadata =
            render_parsed_metadata(:media_metadata)
            |> Map.drop(["upload_date", "timestamp", "thumbnails", "infojson_filename", "requested_subtitles"])
            |> Map.merge(%{"id" => item.media_id, "original_url" => item.original_url, "filepath" => staged_file})

          {:ok, Jason.encode!(metadata)}

        _url, :download_thumbnail, _opts, _template, _addl ->
          {:ok, ""}
      end)

      result = perform_job(MediaDownloadWorker, %{id: item.id, force: true})
      assert Repo.reload!(item).media_filepath == old_filepath
      assert Repo.reload!(other).media_filepath == old_filepath
      assert File.read!(old_filepath) == "original video bytes"
      assert result == {:cancel, :shared_download_path}
      assert Repo.reload!(item).last_error =~ "Another library record"
    end

    test "finalized downloads enqueue a library refresh", %{media_item: media_item} do
      {:ok, _} =
        Settings.update_setting(Settings.record(), %{
          plex_enabled: true,
          plex_url: "http://owned-plex:32400",
          plex_token: "owned"
        })

      assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})
      downloaded = Repo.reload!(media_item)
      assert downloaded.media_filepath
      assert downloaded.media_downloaded_at
      assert_enqueued(worker: Pinchflat.MediaServers.RefreshWorker, args: %{"server_type" => "plex"})
    end

    test "failed downloads do not enqueue a library refresh", %{media_item: media_item} do
      {:ok, _} =
        Settings.update_setting(Settings.record(), %{
          plex_enabled: true,
          plex_url: "http://owned-plex:32400",
          plex_token: "owned"
        })

      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:error, "owned download failure"}
      end)

      assert {:error, :download_failed} = perform_job(MediaDownloadWorker, %{id: media_item.id})
      assert Repo.reload!(media_item).media_downloaded_at == nil
      refute_enqueued(worker: Pinchflat.MediaServers.RefreshWorker)
    end

    test "saves the metadata to the media_item", %{media_item: media_item} do
      assert media_item.metadata == nil
      perform_job(MediaDownloadWorker, %{id: media_item.id})
      assert Repo.reload(media_item).metadata != nil
    end

    test "preserves an existing translated title after metadata is refreshed", %{media_item: media_item} do
      {:ok, media_item} = Media.update_media_item(media_item, %{translated_title: "Übersetzter Titel"})

      assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})

      media_item = Repo.reload!(media_item)
      assert media_item.translated_title == "Übersetzter Titel"
      assert media_item.media_filepath != nil
    end

    test "omits requested subtitles without a filepath from persisted media item", %{media_item: media_item} do
      subtitle_path = "/downloads/subtitles/video.en.srt"

      custom_metadata =
        render_parsed_metadata(:media_metadata)
        |> Map.put("requested_subtitles", %{
          "en" => %{"filepath" => subtitle_path},
          "ko" => %{}
        })
        |> Phoenix.json_library().encode!()

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _ot, _addl -> {:ok, custom_metadata}
        _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
      end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})
      reloaded = Repo.reload!(media_item)

      assert reloaded.subtitle_filepaths == [["en", subtitle_path]]
    end

    test "won't double-schedule downloading jobs", %{media_item: media_item} do
      Oban.insert(MediaDownloadWorker.new(%{id: media_item.id}))
      Oban.insert(MediaDownloadWorker.new(%{id: media_item.id}))

      assert [_] = all_enqueued(worker: MediaDownloadWorker)
    end

    test "sets the job to retryable if the download fails", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:error, "error"}
      end)

      Oban.Testing.with_testing_mode(:inline, fn ->
        {:ok, job} = Oban.insert(MediaDownloadWorker.new(%{id: media_item.id}))

        assert job.state == "retryable"
      end)
    end

    test "sets the job to retryable if the download failed and was retried", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:error, "Unable to communicate with SponsorBlock", 1}
      end)

      Oban.Testing.with_testing_mode(:inline, fn ->
        {:ok, job} = Oban.insert(MediaDownloadWorker.new(%{id: media_item.id}))

        assert job.state == "retryable"
      end)
    end

    test "does not set the job to retryable if retrying wouldn't fix the issue", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:error, "Something something Video unavailable something something", 1}
      end)

      Oban.Testing.with_testing_mode(:inline, fn ->
        {:ok, job} = Oban.insert(MediaDownloadWorker.new(%{id: media_item.id, quality_upgrade?: true}))

        assert job.state == "completed"
      end)
    end

    test "does not set the job to retryable if youtube thinks you're a bot", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:error, "Sign in to confirm you're not a bot", 1}
      end)

      Oban.Testing.with_testing_mode(:inline, fn ->
        {:ok, job} = Oban.insert(MediaDownloadWorker.new(%{id: media_item.id, quality_upgrade?: true}))

        assert job.state == "completed"
      end)
    end

    test "does not set the job to retryable if the remote source rate limits the download", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl ->
          {:error, "ERROR: unable to download video data: HTTP Error 429: Too Many Requests", 1}
      end)

      {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)
      job = Repo.get!(Oban.Job, task.job_id)

      assert {:ok, :non_retry} = MediaDownloadWorker.perform(job)

      task = Repo.reload!(task)
      media_item = Repo.reload!(media_item)

      assert task.progress_status == "Stopped: rate limited by remote source"
      assert media_item.last_error =~ "HTTP Error 429"
      refute media_item.prevent_download
      assert media_item.error_type == :transient
    end

    test "does not retry a download filtered out by yt-dlp", %{media_item: media_item} do
      message = "yt-dlp skipped this media item: 2021-01-12 upload date is not in range 0001-01-01 to 2020-01-11"

      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:skipped, message}
      end)

      {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)
      job = Repo.get!(Oban.Job, task.job_id)

      assert {:ok, :non_retry} = MediaDownloadWorker.perform(job)

      task = Repo.reload!(task)
      media_item = media_item |> Repo.reload!() |> Repo.preload(:source)

      assert task.progress_status == "Skipped: does not match download filters"
      assert media_item.last_error == message
      assert media_item.error_type == :permanent
      assert media_item.prevent_download
      assert media_item.download_prevented_reason == :error
      refute Media.pending_download?(media_item)

      queued_before = all_enqueued(worker: MediaDownloadWorker)
      assert 0 = DownloadingHelpers.enqueue_pending_download_tasks(media_item.source)
      assert all_enqueued(worker: MediaDownloadWorker) == queued_before
      assert [] = DownloadingHelpers.retry_failed_download_tasks(media_item.source)
    end

    test "an explicit force retry still downloads a filtered item", %{media_item: media_item} do
      message = "yt-dlp skipped this media item: 2021-01-12 upload date is not in range 0001-01-01 to 2020-01-11"

      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:skipped, message}
      end)

      assert {:ok, :non_retry} = perform_job(MediaDownloadWorker, %{id: media_item.id})

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
        _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
      end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id, force: true, reset_last_error: true})

      media_item = Repo.reload!(media_item)
      assert media_item.media_filepath
      refute media_item.prevent_download
    end

    test "does not permanently block a download when local staging is unavailable", %{media_item: media_item} do
      staging_root = Path.join(System.tmp_dir!(), "pinchyt-worker-staging-#{System.unique_integer([:positive])}")
      original_staging_root = Application.get_env(:pinchflat, :download_staging_directory)

      File.mkdir_p!(staging_root)
      Application.put_env(:pinchflat, :download_staging_directory, staging_root)
      stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 0} end)

      on_exit(fn ->
        Application.put_env(:pinchflat, :download_staging_directory, original_staging_root)
        File.rm_rf!(staging_root)
      end)

      assert {:ok, :non_retry} = perform_job(MediaDownloadWorker, %{id: media_item.id})

      media_item = Repo.reload!(media_item)
      refute media_item.prevent_download
      assert media_item.error_type == :transient
    end

    test "clears the last error when a manual retry begins", %{media_item: media_item} do
      media_item = Repo.reload!(media_item)
      {:ok, media_item} = Media.update_media_item(media_item, %{last_error: "Old error"})

      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl ->
          assert Repo.reload!(media_item).last_error == nil
          {:error, "New error", 1}
      end)

      assert {:error, :download_failed} =
               perform_job(MediaDownloadWorker, %{id: media_item.id, force: true, reset_last_error: true})

      assert Repo.reload!(media_item).last_error == "New error"
    end

    test "restores the same error if a manual retry fails with the same message", %{media_item: media_item} do
      media_item = Repo.reload!(media_item)
      {:ok, media_item} = Media.update_media_item(media_item, %{last_error: "Same error"})

      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl ->
          assert Repo.reload!(media_item).last_error == nil
          {:error, "Same error", 1}
      end)

      assert {:error, :download_failed} =
               perform_job(MediaDownloadWorker, %{id: media_item.id, force: true, reset_last_error: true})

      assert Repo.reload!(media_item).last_error == "Same error"
    end

    test "keeps the last error cleared if a manual retry succeeds", %{media_item: media_item} do
      media_item = Repo.reload!(media_item)
      {:ok, media_item} = Media.update_media_item(media_item, %{last_error: "Old error"})

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _ot, _addl ->
          assert Repo.reload!(media_item).last_error == nil
          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id, force: true, reset_last_error: true})
      assert Repo.reload!(media_item).last_error == nil
    end

    test "does not set the job to retryable you aren't a member", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl ->
          {:error, "This video is available to this channel's members on level: foo", 1}
      end)

      Oban.Testing.with_testing_mode(:inline, fn ->
        {:ok, job} = Oban.insert(MediaDownloadWorker.new(%{id: media_item.id, quality_upgrade?: true}))

        assert job.state == "completed"
      end)
    end

    test "ensures error are returned in a 2-item tuple", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:error, "error", 1}
      end)

      assert {:error, :download_failed} = perform_job(MediaDownloadWorker, %{id: media_item.id})
    end

    test "does not download if the source is set to not download", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 0, fn _url, :download, _opts, _ot, _addl -> :ok end)

      Sources.update_source(media_item.source, %{download_media: false})

      perform_job(MediaDownloadWorker, %{id: media_item.id})
    end

    test "does not download if the media item is set to not download", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 0, fn _url, :download, _opts, _ot, _addl -> :ok end)

      Media.update_media_item(media_item, %{prevent_download: true})

      perform_job(MediaDownloadWorker, %{id: media_item.id})
    end

    test "saves the file's size to the database", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _ot, _addl ->
          metadata = render_parsed_metadata(:media_metadata)
          FilesystemUtils.write_p!(metadata["filepath"], "test")

          {:ok, Phoenix.json_library().encode!(metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      perform_job(MediaDownloadWorker, %{id: media_item.id})
      media_item = Repo.reload(media_item)

      assert media_item.media_size_bytes > 0
    end

    test "persists detailed progress metrics while downloading", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _ot, addl_opts ->
          progress_handler = Keyword.fetch!(addl_opts, :progress_handler)

          progress_handler.(%{
            progress_percent: 50.0,
            progress_status: "Downloading",
            progress_downloaded_bytes: 512,
            progress_total_bytes: 1024,
            progress_eta_seconds: 4,
            progress_speed_bytes_per_second: 128
          })

          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)
      job = Repo.get!(Oban.Job, task.job_id)

      assert :ok = MediaDownloadWorker.perform(job)

      task = Repo.reload!(task)

      assert task.progress_downloaded_bytes == 512
      assert task.progress_total_bytes == 1024
      assert task.progress_eta_seconds == 4
      assert task.progress_speed_bytes_per_second == 128
    end

    test "does not set redownloaded_at by default", %{media_item: media_item} do
      perform_job(MediaDownloadWorker, %{id: media_item.id})
      media_item = Repo.reload(media_item)

      assert media_item.media_redownloaded_at == nil
    end

    test "does not blow up if the record doesn't exist" do
      assert :ok = perform_job(MediaDownloadWorker, %{id: 0})
    end

    test "sets the no_force_overwrites runner option", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, opts, _ot, _addl ->
          assert :no_force_overwrites in opts
          refute :force_overwrites in opts

          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      perform_job(MediaDownloadWorker, %{id: media_item.id})
    end

    test "does not download if the media item isn't pending download", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 0, fn _url, :download, _opts, _ot, _addl -> :ok end)

      Media.update_media_item(media_item, %{media_filepath: "foo.mp4"})

      perform_job(MediaDownloadWorker, %{id: media_item.id})
    end
  end

  describe "perform/1 when ignore_unavailable_media is enabled" do
    setup %{media_item: media_item} do
      Settings.set(ignore_unavailable_media: true)

      {:ok, %{media_item: media_item}}
    end

    test "marks unavailable media as a permanent prevented error", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 1, fn
        _url, :download, _opts, _ot, _addl -> {:error, "Video unavailable", 1}
      end)

      assert {:ok, :non_retry} = perform_job(MediaDownloadWorker, %{id: media_item.id})

      media_item = Repo.reload(media_item)
      assert media_item.prevent_download == true
      assert media_item.download_prevented_reason == :error
      assert media_item.error_type == :permanent
      assert media_item.last_error == "Video unavailable"
    end

    test "records when and why the item was skipped", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 1, fn
        _url, :download, _opts, _ot, _addl -> {:error, "Video unavailable", 1}
      end)

      assert {:ok, :non_retry} = perform_job(MediaDownloadWorker, %{id: media_item.id})

      media_item = Repo.reload(media_item)
      assert media_item.unavailable_at != nil
      assert media_item.unavailable_reason == "Video unavailable"
    end

    test "ignores members-only content", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 1, fn
        _url, :download, _opts, _ot, _addl ->
          {:error, "ERROR: [youtube] Join this channel to get access to members-only content like this video", 1}
      end)

      assert {:ok, :non_retry} = perform_job(MediaDownloadWorker, %{id: media_item.id})

      media_item = Repo.reload(media_item)
      assert media_item.prevent_download == true
      assert media_item.unavailable_reason == "Join this channel to get access to members-only content"
    end

    test "does not ignore unrelated download errors", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 1, fn
        _url, :download, _opts, _ot, _addl -> {:error, "Some unrelated error", 1}
      end)

      assert {:error, :download_failed} = perform_job(MediaDownloadWorker, %{id: media_item.id})

      media_item = Repo.reload(media_item)
      assert media_item.prevent_download == false
      assert media_item.unavailable_at == nil
    end
  end

  describe "perform/1 when ignore_unavailable_media is disabled" do
    test "marks unavailable media as a permanent prevented error", %{media_item: media_item} do
      Settings.set(ignore_unavailable_media: false)

      expect(YtDlpRunnerMock, :run, 1, fn
        _url, :download, _opts, _ot, _addl -> {:error, "Video unavailable", 1}
      end)

      perform_job(MediaDownloadWorker, %{id: media_item.id})

      media_item = Repo.reload(media_item)
      assert media_item.prevent_download == true
      assert media_item.download_prevented_reason == :error
      assert media_item.error_type == :permanent
      assert media_item.last_error =~ "Video unavailable"
    end
  end

  describe "perform/1 for scheduled YouTube broadcasts" do
    test "snoozes a countdown without permanently blocking the recording" do
      item = media_item_fixture(%{media_filepath: nil, livestream: true})

      expect(YtDlpRunnerMock, :run, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:error, "ERROR: [youtube] example: This live event will begin in 5 hours.\n", 1}
      end)

      {:ok, task} = MediaDownloadWorker.kickoff_with_task(item)
      job = Repo.get!(Oban.Job, task.job_id)

      assert {:snooze, 19_800} = MediaDownloadWorker.perform(job)
      assert Repo.reload!(task).progress_status =~ "Waiting for broadcast"
      refute Repo.reload!(item).prevent_download
      assert is_nil(Repo.reload!(item).last_error)
    end

    test "a Premiere precheck snoozes without recording a download failure" do
      item = media_item_fixture(%{media_filepath: nil, livestream: true})

      expect(YtDlpRunnerMock, :run, fn _url, :get_downloadable_status, _opts, _ot, _addl ->
        {:error, "ERROR: [youtube] example: Premiere will begin shortly\n", 1}
      end)

      assert {:snooze, 1800} = perform_job(MediaDownloadWorker, %{id: item.id})
      current = Repo.reload!(item)
      refute current.prevent_download
      assert is_nil(current.last_error)
    end

    test "caps distant countdowns at one day", %{media_item: item} do
      expect(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:error, "This live event will begin in 2 days.", 1}
      end)

      assert {:snooze, 86_400} = perform_job(MediaDownloadWorker, %{id: item.id})
      assert is_nil(Repo.reload!(item).last_error)
    end
  end

  describe "perform/1 for live broadcasts" do
    test "an old announcement starts its retry window only when it goes live" do
      item = media_item_fixture(%{media_filepath: nil, livestream: true, uploaded_at: hours_ago(168)})

      expect(YtDlpRunnerMock, :run, fn _url, :get_downloadable_status, _opts, _ot, _addl ->
        {:ok, Jason.encode!(%{"live_status" => "is_upcoming"})}
      end)

      assert {:snooze, 1800} = perform_job(MediaDownloadWorker, %{id: item.id})
      assert is_nil(Repo.reload!(item).last_error)

      expect(YtDlpRunnerMock, :run, fn _url, :get_downloadable_status, _opts, template, _addl ->
        assert template =~ "release_timestamp"
        {:ok, Jason.encode!(%{"live_status" => "is_live", "release_timestamp" => DateTime.to_unix(hours_ago(1))})}
      end)

      assert {:snooze, 1800} = perform_job(MediaDownloadWorker, %{id: item.id})
      refute Repo.reload!(item).prevent_download
      assert is_nil(Repo.reload!(item).last_error)
    end

    test "a new job for an old active stream stops automatic retries" do
      item = media_item_fixture(%{media_filepath: nil, livestream: true, uploaded_at: now()})

      expect(YtDlpRunnerMock, :run, fn _url, :get_downloadable_status, _opts, _ot, _addl ->
        {:ok, Jason.encode!(%{"live_status" => "is_live", "release_timestamp" => DateTime.to_unix(hours_ago(73))})}
      end)

      assert {:ok, :non_retry} = perform_job(MediaDownloadWorker, %{id: item.id})
      blocked = Repo.reload!(item)
      assert blocked.prevent_download
      assert blocked.download_prevented_reason == :error
      assert blocked.last_error =~ "72 hours"
      assert is_nil(blocked.media_filepath)
      assert :ok = perform_job(MediaDownloadWorker, %{id: item.id})
    end
  end

  describe "perform/1 when the stream ended but YouTube is still processing it" do
    defp hours_ago(hours), do: DateTime.add(now(), -hours * 60, :minute)

    test "snoozes for 30 minutes and reports the next check without failing the item" do
      media_item = media_item_fixture(%{media_filepath: nil, livestream: true, uploaded_at: now()})

      expect(YtDlpRunnerMock, :run, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, Phoenix.json_library().encode!(%{"live_status" => "post_live"})}
      end)

      {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)
      job = Repo.get!(Oban.Job, task.job_id)

      assert {:snooze, 1800} = MediaDownloadWorker.perform(job)

      task = Repo.reload!(task)
      media_item = Repo.reload!(media_item)

      assert is_nil(media_item.media_filepath)
      assert is_nil(media_item.error_type)
      refute media_item.prevent_download
      assert is_nil(media_item.last_error)

      assert task.progress_status =~ "Stream ended"
      assert task.progress_status =~ "still processing"
      assert task.progress_status =~ "Next check at"
      assert task.progress_status =~ "UTC"
    end

    test "a later recheck downloads the recording once it is processed" do
      media_item = media_item_fixture(%{media_filepath: nil, livestream: true, uploaded_at: now()})

      expect(YtDlpRunnerMock, :run, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, Phoenix.json_library().encode!(%{"live_status" => "post_live"})}
      end)

      {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)
      job = Repo.get!(Oban.Job, task.job_id)

      assert {:snooze, 1800} = MediaDownloadWorker.perform(job)

      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, Phoenix.json_library().encode!(%{"live_status" => "was_live"})}

        _url, :download, opts, _ot, _addl ->
          assert :no_simulate in opts
          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      assert :ok = MediaDownloadWorker.perform(job)

      downloaded = Repo.reload!(media_item)
      assert is_binary(downloaded.media_filepath)
      assert %DateTime{} = downloaded.media_downloaded_at
      assert is_nil(downloaded.last_error)
    end

    test "gives up after 72 hours from the upload time" do
      media_item =
        media_item_fixture(%{media_filepath: nil, livestream: true, uploaded_at: hours_ago(73)})

      expect(YtDlpRunnerMock, :run, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, Phoenix.json_library().encode!(%{"live_status" => "post_live"})}
      end)

      assert {:ok, :non_retry} = perform_job(MediaDownloadWorker, %{id: media_item.id})

      media_item = Repo.reload!(media_item)

      assert media_item.last_error =~ "still processing the recording after 72 hours"
      assert media_item.error_type == :transient
      refute media_item.prevent_download
      assert is_nil(media_item.media_filepath)
    end

    test "the upload time is the limit even when the job is older" do
      # `uploaded_at` is required and NOT NULL at the database level, so the job's
      # insert time is only a fallback for records that predate that constraint.
      # This proves the upload time takes precedence.
      media_item = media_item_fixture(%{media_filepath: nil, livestream: true, uploaded_at: now()})

      expect(YtDlpRunnerMock, :run, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, Phoenix.json_library().encode!(%{"live_status" => "post_live"})}
      end)

      job =
        %Oban.Job{
          id: media_item.id,
          args: %{"id" => media_item.id},
          inserted_at: hours_ago(73) |> DateTime.truncate(:second),
          max_attempts: 20,
          attempt: 1,
          queue: "media_fetching",
          worker: "Pinchflat.Downloading.MediaDownloadWorker",
          state: "executing"
        }

      assert {:snooze, 1800} = MediaDownloadWorker.perform(job)

      media_item = Repo.reload!(media_item)
      assert is_nil(media_item.last_error)
    end
  end

  describe "perform/1 when testing forced downloads" do
    test "ignores 'prevent_download' if forced", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
        _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
      end)

      Sources.update_source(media_item.source, %{download_media: false})
      Media.update_media_item(media_item, %{prevent_download: true})

      perform_job(MediaDownloadWorker, %{id: media_item.id, force: true})
    end

    test "ignores whether the media item is pending when forced", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
        _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
      end)

      Media.update_media_item(media_item, %{media_filepath: "foo.mp4"})

      perform_job(MediaDownloadWorker, %{id: media_item.id, force: true})
    end

    test "sets force_overwrites runner option", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, opts, _ot, _addl ->
          assert :force_overwrites in opts
          refute :no_force_overwrites in opts

          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      perform_job(MediaDownloadWorker, %{id: media_item.id, force: true})
    end
  end

  describe "perform/1 when testing download precheck skipping" do
    test "skips the separate precheck for non-livestream downloads", %{media_item: media_item} do
      media_item = Repo.reload!(media_item)

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _ot, addl ->
          assert {:use_cookies, false} in addl
          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      perform_job(MediaDownloadWorker, %{id: media_item.id})
    end

    test "still runs the precheck for livestream downloads even when cookies are enabled" do
      source = source_fixture(%{cookie_behaviour: :all_operations})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, livestream: true})

      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, addl ->
          assert {:use_cookies, true} in addl
          {:ok, "{}"}

        _url, :download, _opts, _ot, addl ->
          assert {:use_cookies, true} in addl
          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      perform_job(MediaDownloadWorker, %{id: media_item.id})
    end
  end

  describe "perform/1 when logging skipped downloads" do
    test "logs when source downloads are disabled", %{media_item: media_item} do
      Sources.update_source(media_item.source, %{download_media: false})

      log =
        capture_log([level: :info], fn ->
          assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})
        end)

      assert log =~ "media_download_skipped"
      assert log =~ "reason=source_downloads_disabled"
    end

    test "logs when the media item is prevented", %{media_item: media_item} do
      Media.update_media_item(media_item, %{prevent_download: true})

      log =
        capture_log([level: :info], fn ->
          assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})
        end)

      assert log =~ "media_download_skipped"
      assert log =~ "reason=item_prevented"
    end

    test "logs when the media item is not pending", %{media_item: media_item} do
      Media.update_media_item(media_item, %{media_filepath: "foo.mp4"})

      log =
        capture_log([level: :info], fn ->
          assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})
        end)

      assert log =~ "media_download_skipped"
      assert log =~ "reason=item_not_pending"
    end

    test "logs when the media item is filtered by source rules" do
      profile = media_profile_fixture(%{shorts_behaviour: :exclude})
      source = source_fixture(%{media_profile_id: profile.id})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, short_form_content: true})

      log =
        capture_log([level: :info], fn ->
          assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})
        end)

      assert log =~ "media_download_skipped"
      assert log =~ "reason=format_or_profile_mismatch"
    end
  end

  describe "perform/1 when testing the rolling download cutoff" do
    test "skips an item outside the rolling window but still downloads when forced" do
      source = source_fixture(%{download_cutoff_days: 2})

      media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          uploaded_at: now_minus(10, :days)
        })

      log =
        capture_log([level: :info], fn ->
          assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})
        end)

      assert log =~ "media_download_skipped"
      assert log =~ "reason=format_or_profile_mismatch"
      refute Repo.reload!(media_item).media_filepath

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
        _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
      end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id, force: true})
      assert Repo.reload!(media_item).media_filepath
    end
  end

  describe "perform/1 when testing the playlist owner lock" do
    test "skips an item uploaded by another channel without calling yt-dlp" do
      source = source_fixture(%{only_owner_uploads: true, owner_channel_id: "UC_owner"})

      media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          channel_id: "UC_other"
        })

      expect(YtDlpRunnerMock, :run, 0, fn _url, _action, _opts, _ot, _addl -> :ok end)

      log =
        capture_log([level: :info], fn ->
          assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})
        end)

      assert log =~ "media_download_skipped"
      assert log =~ "reason=format_or_profile_mismatch"
      refute Repo.reload!(media_item).media_filepath
    end
  end

  describe "perform/1 when testing re-downloads" do
    test "skips an automatic upgrade that expires while queued" do
      profile = media_profile_fixture(%{redownload_delay_days: 2})
      source = source_fixture(%{media_profile_id: profile.id, retention_period_days: 4})

      item =
        media_item_with_attachments(%{
          source_id: source.id,
          uploaded_at: now_minus(4, :days),
          media_downloaded_at: now_minus(3, :days)
        })

      perform_job(Pinchflat.Downloading.MediaQualityUpgradeWorker, %{})
      assert [job] = all_enqueued(worker: MediaDownloadWorker, args: %{id: item.id})

      # Move the fixture's timestamps back to simulate time spent in the queue.
      expired_downloaded_at = now_minus(5, :days) |> DateTime.truncate(:second)

      Media.update_media_item(item, %{
        uploaded_at: now_minus(6, :days),
        media_downloaded_at: expired_downloaded_at
      })

      expect(YtDlpRunnerMock, :run, 0, fn _url, _action, _opts, _ot, _addl -> :ok end)

      log =
        capture_log(fn ->
          assert :ok = perform_job(MediaDownloadWorker, job.args)
        end)

      assert log =~ "reason=retention_expired"
      assert Repo.reload!(item).media_downloaded_at == expired_downloaded_at
      assert is_nil(Repo.reload!(item).media_redownloaded_at)
      assert File.exists?(item.media_filepath)
    end

    test "rechecks inherited profile retention when an upgrade runs after a profile edit" do
      profile = media_profile_fixture(%{redownload_delay_days: 2, retention_period_days: 10})
      source = source_fixture(%{media_profile_id: profile.id, retention_period_days: nil})

      item =
        media_item_with_attachments(%{
          source_id: source.id,
          uploaded_at: now_minus(4, :days),
          media_downloaded_at: now_minus(3, :days)
        })

      perform_job(Pinchflat.Downloading.MediaQualityUpgradeWorker, %{})
      assert [job] = all_enqueued(worker: MediaDownloadWorker, args: %{id: item.id})
      {:ok, _} = Pinchflat.Profiles.update_media_profile(profile, %{retention_period_days: 2})
      expect(YtDlpRunnerMock, :run, 0, fn _url, _action, _opts, _ot, _addl -> :ok end)

      log = capture_log(fn -> assert :ok = perform_job(MediaDownloadWorker, job.args) end)
      assert log =~ "reason=retention_expired"
      assert File.exists?(item.media_filepath)
    end

    test "allows protected and forced upgrades after the retention period" do
      for {prevent_culling, force} <- [{true, false}, {false, true}] do
        source = source_fixture(%{retention_period_days: 2})

        item =
          media_item_fixture(%{
            source_id: source.id,
            uploaded_at: now_minus(6, :days),
            media_downloaded_at: now_minus(5, :days),
            prevent_culling: prevent_culling
          })

        expect(YtDlpRunnerMock, :run, 2, fn
          _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
          _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
        end)

        assert :ok = perform_job(MediaDownloadWorker, %{id: item.id, quality_upgrade?: true, force: force})
        assert Repo.reload!(item).media_redownloaded_at
      end
    end

    test "sets redownloaded_at on the media_item", %{media_item: media_item} do
      perform_job(MediaDownloadWorker, %{id: media_item.id, quality_upgrade?: true})
      media_item = Repo.reload(media_item)

      assert media_item.media_redownloaded_at != nil
    end

    test "a quality upgrade uses accurate cuts with the source's SponsorBlock categories" do
      profile =
        media_profile_fixture(%{
          redownload_delay_days: 4,
          sponsorblock_remove_categories: ["sponsor"],
          sponsorblock_accurate_cuts: true
        })

      source =
        source_fixture(%{
          media_profile_id: profile.id,
          sponsorblock_remove_categories: ["intro"]
        })

      media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(6, :days),
          media_downloaded_at: now_minus(5, :days)
        })

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}

        _url, :download, opts, _ot, _addl ->
          assert {:sponsorblock_remove, "intro"} in opts
          refute {:sponsorblock_remove, "sponsor"} in opts
          assert {:postprocessor_args, "ModifyChapters+ffmpeg_i:-copyts -segment_time_metadata 1"} in opts

          {:ok, render_metadata(:media_metadata)}
      end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id, quality_upgrade?: true})
    end

    test "ignores whether the media item is pending when re-downloaded", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
        _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
      end)

      Media.update_media_item(media_item, %{media_filepath: "foo.mp4"})

      perform_job(MediaDownloadWorker, %{id: media_item.id, quality_upgrade?: true})
    end

    test "doesn't redownload if the source is set to not download", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 0, fn _url, :download, _opts, _ot, _addl -> :ok end)

      Sources.update_source(media_item.source, %{download_media: false})

      perform_job(MediaDownloadWorker, %{id: media_item.id, quality_upgrade?: true})
    end

    test "doesn't redownload if the media item is set to not download", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 0, fn _url, :download, _opts, _ot, _addl -> :ok end)

      Media.update_media_item(media_item, %{prevent_download: true})

      perform_job(MediaDownloadWorker, %{id: media_item.id, quality_upgrade?: true})
    end

    test "sets force_overwrites runner option", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, opts, _ot, _addl ->
          assert :force_overwrites in opts
          refute :no_force_overwrites in opts

          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      perform_job(MediaDownloadWorker, %{id: media_item.id, force: true})
    end

    test "a successful Shorts replacement uses the new template and then removes the old file" do
      stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 1_000_000} end)

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :download, opts, _ot, _addl ->
          assert String.ends_with?(Path.dirname(opts[:output]), "/shorts")
          filepath = opts |> Keyword.fetch!(:output) |> Path.dirname() |> Path.join("new-video.mp4")
          File.mkdir_p!(Path.dirname(filepath))
          File.write!(filepath, "completed replacement")

          metadata =
            render_parsed_metadata(:media_metadata)
            |> Map.merge(%{
              "filepath" => filepath,
              "infojson_filename" => nil,
              "requested_subtitles" => nil,
              "thumbnails" => nil
            })

          {:ok, Phoenix.json_library().encode!(metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      profile = media_profile_fixture(%{output_path_template_shorts: "shorts/{{ title }}.{{ ext }}"})
      source = source_fixture(%{media_profile_id: profile.id})
      old_media_item = media_item_with_attachments(%{source_id: source.id, short_form_content: true})
      perform_job(MediaDownloadWorker, %{id: old_media_item.id, force: true})
      updated_media_item = Repo.reload(old_media_item)

      assert updated_media_item.short_form_content
      assert updated_media_item.media_filepath != old_media_item.media_filepath
      refute File.exists?(old_media_item.media_filepath)
      assert File.exists?(updated_media_item.media_filepath)

      assert updated_media_item.media_filepath ==
               Path.join(Application.fetch_env!(:pinchflat, :media_directory), "shorts/new-video.mp4")
    end

    test "a failed Shorts replacement preserves the existing file and database path" do
      stub(DiskSpaceCheckerMock, :available_bytes, fn _ -> {:ok, 1_000_000} end)
      profile = media_profile_fixture(%{output_path_template_shorts: "shorts/{{ title }}.{{ ext }}"})
      source = source_fixture(%{media_profile_id: profile.id})
      item = media_item_with_attachments(%{source_id: source.id, short_form_content: true})
      original = File.read!(item.media_filepath)

      expect(YtDlpRunnerMock, :run, fn _, :download, opts, _, _ ->
        assert String.ends_with?(Path.dirname(opts[:output]), "/shorts")
        {:error, "synthetic replacement failure", 1}
      end)

      assert {:error, :download_failed} = perform_job(MediaDownloadWorker, %{id: item.id, force: true})
      assert Repo.reload!(item).media_filepath == item.media_filepath
      assert File.read!(item.media_filepath) == original
    end
  end

  describe "perform/1 when testing user script callbacks" do
    test "calls the media_pre_download user script runner", %{media_item: media_item} do
      expect(UserScriptRunnerMock, :run, fn :media_pre_download, data ->
        assert data.id == media_item.id

        {:ok, "", 0}
      end)

      expect(UserScriptRunnerMock, :run, fn :media_downloaded, _ -> {:ok, "", 0} end)

      perform_job(MediaDownloadWorker, %{id: media_item.id})
    end

    test "does not download the media if the pre-download script returns an error", %{media_item: media_item} do
      expect(UserScriptRunnerMock, :run, fn :media_pre_download, _ -> {:ok, "", 1} end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})
      media_item = Repo.reload!(media_item)

      refute media_item.media_filepath
      assert media_item.prevent_download
    end

    test "downloads media if the pre-download script is not present", %{media_item: media_item} do
      expect(UserScriptRunnerMock, :run, fn :media_pre_download, _ -> {:ok, :no_executable} end)
      expect(UserScriptRunnerMock, :run, fn :media_downloaded, _ -> {:ok, :no_executable} end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: media_item.id})
      media_item = Repo.reload!(media_item)

      assert media_item.media_filepath
      refute media_item.prevent_download
    end

    test "calls the media_downloaded user script runner", %{media_item: media_item} do
      expect(UserScriptRunnerMock, :run, fn :media_pre_download, _ -> {:ok, "", 0} end)

      expect(UserScriptRunnerMock, :run, fn :media_downloaded, data ->
        assert data.id == media_item.id

        {:ok, "", 0}
      end)

      perform_job(MediaDownloadWorker, %{id: media_item.id})
    end
  end

  describe "perform/1 when ordered codec plugin is unavailable" do
    test "snoozes the job without marking the media item permanently prevented", %{media_item: media_item} do
      Settings.set(video_codec_preference: "vp9,avc,av1")

      missing_dir = Path.join(System.tmp_dir!(), "nonexistent-app-plugins-#{System.unique_integer([:positive])}")
      Application.put_env(:pinchflat, :yt_dlp_app_plugin_dir, missing_dir)
      on_exit(fn -> Application.delete_env(:pinchflat, :yt_dlp_app_plugin_dir) end)

      assert {:snooze, 60} = perform_job(MediaDownloadWorker, %{id: media_item.id})

      reloaded = Repo.reload!(media_item)
      assert reloaded.prevent_download == false
      assert is_nil(reloaded.download_prevented_reason)
      assert is_nil(reloaded.error_type)
    end

    test "snoozes the job when yt-dlp fails at runtime with KeyError CodecOrderPP", %{
      media_item: media_item
    } do
      dir = Path.join(System.tmp_dir!(), "mock-plugins-#{System.unique_integer([:positive])}")
      nested = Path.join([dir, "pinchflat_ngx_codec_order", "yt_dlp_plugins", "postprocessor"])
      File.mkdir_p!(nested)
      File.write!(Path.join(nested, "codec_order.py"), "class CodecOrderPP:\n    pass\n")
      Application.put_env(:pinchflat, :yt_dlp_app_plugin_dir, dir)

      on_exit(fn ->
        Application.delete_env(:pinchflat, :yt_dlp_app_plugin_dir)
        File.rm_rf(dir)
      end)

      Settings.set(video_codec_preference: "vp9,avc,av1")

      stub(UserScriptRunnerMock, :run, fn _event, _data -> {:ok, "", 0} end)

      expect(YtDlpRunnerMock, :run, fn _url, :download, _opts, _template, _extra ->
        {:error, "Traceback (most recent call last):\nKeyError: 'CodecOrderPP'", 1}
      end)

      assert {:snooze, 60} = perform_job(MediaDownloadWorker, %{id: media_item.id})

      reloaded = Repo.reload!(media_item)
      assert reloaded.prevent_download == false
      assert is_nil(reloaded.download_prevented_reason)
      assert is_nil(reloaded.error_type)
    end
  end

  describe "perform/1 with title_episode and title_episode_season template" do
    test "persists Season 2300/S2300E2301 paths and matching NFO tags for matched titles, and date fallback for unmatched" do
      profile =
        media_profile_fixture(%{
          output_path_template:
            "Season {{ title_episode_season }}/S{{ title_episode_season }}E{{ title_episode }} - {{ title }}.{{ ext }}",
          download_thumbnail: true,
          download_nfo: true
        })

      source = source_fixture(%{media_profile_id: profile.id})

      matched =
        %{
          media_filepath: nil,
          source_id: source.id,
          title: "My Show - Episode 2301"
        }
        |> media_item_fixture()

      unmatched =
        %{
          media_filepath: nil,
          source_id: source.id,
          title: "Promo - Coming soon"
        }
        |> media_item_fixture()

      stub(UserScriptRunnerMock, :run, fn _event, _data -> {:ok, "", 0} end)
      stub(HTTPClientMock, :get, fn _url, _headers, _opts -> {:ok, "thumb"} end)

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, "{}"}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}

        _url, :download, opts, _ot, _addl ->
          # The thumbnail step adds its own `output: "thumbnail:..."` option; use the media one.
          [output_template] = for {:output, value} <- opts, not String.starts_with?(value, "thumbnail:"), do: value

          if String.contains?(output_template, "Season 2300/S2300E2301") do
            target =
              String.replace(
                output_template,
                ["%(title)S", "%(ext)S"],
                fn
                  "%(title)S" -> "My Show - Episode 2301"
                  "%(ext)S" -> "mp4"
                end
              )

            thumb_target = Path.rootname(target) <> ".jpg"
            File.mkdir_p!(Path.dirname(target))
            File.write!(target, "video")
            File.write!(thumb_target, "thumb")

            {:ok,
             render_parsed_metadata(:media_metadata)
             |> Map.merge(%{
               "id" => matched.media_id,
               "title" => matched.title,
               "uploader" => "Example Channel",
               "description" => "desc",
               "upload_date" => "20210309",
               "filepath" => target,
               "thumbnails" => [%{"filepath" => thumb_target}]
             })
             |> Jason.encode!()}
          else
            target =
              String.replace(
                output_template,
                ["%(upload_date>%Y)S", "%(upload_date>%m%d)S", "%(title)S", "%(ext)S"],
                fn
                  "%(upload_date>%Y)S" -> "2021"
                  "%(upload_date>%m%d)S" -> "0309"
                  "%(title)S" -> "Promo - Coming soon"
                  "%(ext)S" -> "mp4"
                end
              )

            thumb_target = Path.rootname(target) <> ".jpg"
            File.mkdir_p!(Path.dirname(target))
            File.write!(target, "video")
            File.write!(thumb_target, "thumb")

            {:ok,
             render_parsed_metadata(:media_metadata)
             |> Map.merge(%{
               "id" => unmatched.media_id,
               "title" => unmatched.title,
               "uploader" => "Example Channel",
               "description" => "desc",
               "upload_date" => "20210309",
               "filepath" => target,
               "thumbnails" => [%{"filepath" => thumb_target}]
             })
             |> Jason.encode!()}
          end
      end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: matched.id})
      reloaded_matched = Repo.reload!(matched)
      assert String.starts_with?(reloaded_matched.media_filepath, "/tmp/test/media/")

      assert String.ends_with?(
               reloaded_matched.media_filepath,
               "Season 2300/S2300E2301 - My Show - Episode 2301.mp4"
             )

      assert Path.rootname(reloaded_matched.thumbnail_filepath) == Path.rootname(reloaded_matched.media_filepath)
      assert Path.rootname(reloaded_matched.nfo_filepath) == Path.rootname(reloaded_matched.media_filepath)

      nfo = File.read!(reloaded_matched.nfo_filepath)
      assert nfo =~ "<season>2300</season>"
      assert nfo =~ "<episode>2301</episode>"

      assert :ok = perform_job(MediaDownloadWorker, %{id: unmatched.id})
      reloaded_unmatched = Repo.reload!(unmatched)
      assert String.starts_with?(reloaded_unmatched.media_filepath, "/tmp/test/media/")
      assert String.ends_with?(reloaded_unmatched.media_filepath, "Season 2021/S2021E0309 - Promo - Coming soon.mp4")
    end
  end

  describe "manual force redownload timestamps" do
    test "updates media_redownloaded_at while preserving media_downloaded_at" do
      source = source_fixture()
      original_downloaded_at = ~U[2026-12-01 10:00:00Z]

      item =
        media_item_fixture(%{
          source_id: source.id,
          media_id: "manual_force_ts",
          media_filepath: "/tmp/test/media/manual_force_ts.mp4",
          media_downloaded_at: original_downloaded_at,
          media_redownloaded_at: nil
        })

      File.mkdir_p!(Path.dirname(item.media_filepath))
      File.write!(item.media_filepath, "old bytes")

      stub(YtDlpRunnerMock, :run, fn
        _url, :download, opts, _template, _addl ->
          output = opts[:output] |> String.replace("%(title)S.%(ext)s", "video.mp4")
          File.mkdir_p!(Path.dirname(output))
          File.write!(output, "new bytes")

          info =
            render_parsed_metadata(:media_metadata)
            |> Map.drop(["upload_date", "timestamp", "thumbnails", "infojson_filename", "requested_subtitles"])
            |> Map.merge(%{
              "id" => item.media_id,
              "title" => item.title,
              "original_url" => item.original_url,
              "duration" => 120,
              "filepath" => output
            })

          {:ok, Jason.encode!(info)}

        _url, :download_thumbnail, _opts, _template, _addl ->
          {:ok, ""}
      end)

      stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 10_000_000_000} end)

      assert :ok = perform_job(MediaDownloadWorker, %{id: item.id, force: true})
      reloaded = Repo.reload!(item)
      assert reloaded.media_downloaded_at == original_downloaded_at
      assert %DateTime{} = reloaded.media_redownloaded_at
      assert DateTime.compare(reloaded.media_redownloaded_at, original_downloaded_at) == :gt
    end
  end
end
