defmodule Pinchflat.Downloading.QualityCheckTest do
  use Pinchflat.DataCase

  import Mox
  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Downloading.QualityCheckDispatcherWorker
  alias Pinchflat.Downloading.QualityCheckWorker
  alias Pinchflat.Downloading.QualityUpgradeCheck
  alias Pinchflat.LegacyMigration.Record
  alias Pinchflat.Repo

  setup :verify_on_exit!

  setup do
    Pinchflat.Settings.set(video_codec_preference: "")
    Pinchflat.Settings.set(audio_codec_preference: "")

    profile = media_profile_fixture(%{preferred_resolution: :"2160p", quality_check_delay_minutes: 30})
    source = source_fixture(%{media_profile_id: profile.id})

    {:ok, profile: profile, source: source}
  end

  describe "QualityUpgradeCheck.check/1" do
    test "returns :skipped for an audio-only profile" do
      profile = media_profile_fixture(%{preferred_resolution: :audio, quality_check_delay_minutes: 30})
      source = source_fixture(%{media_profile_id: profile.id})
      item = due_item(source, %{video_height: 360})

      assert :skipped = QualityUpgradeCheck.check(item)
    end

    test "returns :queued and enqueues quality_upgrade? when higher height is available", %{source: source} do
      item = due_item(source, %{video_height: 1080})

      expect(YtDlpRunnerMock, :run, fn _url, :check_formats, _opts, _template, _addl ->
        formats = [%{"height" => 1080, "vcodec" => "avc1"}, %{"height" => 2160, "vcodec" => "vp9"}]
        {:ok, Phoenix.json_library().encode!(%{"formats" => formats, "height" => 2160})}
      end)

      assert :queued = QualityUpgradeCheck.check(item)
      assert_enqueued(worker: MediaDownloadWorker, args: %{id: item.id, quality_upgrade?: true})
    end

    test "returns :unchanged and does not enqueue when best format matches", %{source: source} do
      item = due_item(source, %{video_height: 1080})

      expect(YtDlpRunnerMock, :run, fn _url, :check_formats, _opts, _template, _addl ->
        formats = [%{"height" => 1080, "vcodec" => "avc1"}]
        {:ok, Phoenix.json_library().encode!(%{"formats" => formats, "height" => 1080})}
      end)

      assert :unchanged = QualityUpgradeCheck.check(item)
      refute_enqueued(worker: MediaDownloadWorker, args: %{id: item.id})
    end

    test "returns {:error, reason} when yt-dlp fails", %{source: source} do
      item = due_item(source, %{video_height: 1080})

      expect(YtDlpRunnerMock, :run, fn _url, :check_formats, _opts, _template, _addl ->
        {:error, "HTTP 429", 1}
      end)

      assert {:error, _reason} = QualityUpgradeCheck.check(item)
      refute_enqueued(worker: MediaDownloadWorker, args: %{id: item.id})
    end
  end

  describe "QualityCheckWorker" do
    test "marks quality_checked_at on :queued, :unchanged, and :skipped", %{source: source} do
      queued_item = due_item(source, %{video_height: 1080})
      unchanged_item = due_item(source, %{video_height: 1080})
      skipped_item = due_item(source, %{video_height: 2160})

      expect(YtDlpRunnerMock, :run, 2, fn url, :check_formats, _opts, _template, _addl ->
        height = if url == queued_item.original_url, do: 1440, else: 1080
        formats = [%{"height" => height, "vcodec" => "avc1"}]
        {:ok, Phoenix.json_library().encode!(%{"formats" => formats, "height" => height})}
      end)

      assert :ok = perform_job(QualityCheckWorker, %{id: queued_item.id})
      assert :ok = perform_job(QualityCheckWorker, %{id: unchanged_item.id})
      assert :ok = perform_job(QualityCheckWorker, %{id: skipped_item.id})

      assert %DateTime{} = Repo.reload!(queued_item).quality_checked_at
      assert %DateTime{} = Repo.reload!(unchanged_item).quality_checked_at
      assert %DateTime{} = Repo.reload!(skipped_item).quality_checked_at
    end

    test "returns error and leaves unchecked on non-final failed attempt", %{source: source} do
      item = due_item(source, %{video_height: 1080})

      expect(YtDlpRunnerMock, :run, fn _url, :check_formats, _opts, _template, _addl ->
        {:error, "network timeout", 1}
      end)

      assert {:error, _} = perform_job(QualityCheckWorker, %{id: item.id}, attempt: 1, max_attempts: 3)
      assert is_nil(Repo.reload!(item).quality_checked_at)
    end

    test "marks checked and returns :ok on final failed attempt", %{source: source} do
      item = due_item(source, %{video_height: 1080})

      expect(YtDlpRunnerMock, :run, fn _url, :check_formats, _opts, _template, _addl ->
        {:error, "HTTP 403", 1}
      end)

      assert :ok = perform_job(QualityCheckWorker, %{id: item.id}, attempt: 3, max_attempts: 3)
      assert %DateTime{} = Repo.reload!(item).quality_checked_at
    end

    test "skips when item is no longer due", %{source: source} do
      item = due_item(source, %{video_height: 1080, quality_checked_at: now_minus(60, :minutes)})

      assert :ok = perform_job(QualityCheckWorker, %{id: item.id})
      refute_enqueued(worker: MediaDownloadWorker, args: %{id: item.id})
    end
  end

  describe "QualityCheckDispatcherWorker" do
    test "runs every 10 minutes in the runtime Oban cron config" do
      plugins = Application.get_env(:pinchflat, Oban)[:plugins]
      assert {Oban.Plugins.Cron, [crontab: crontab]} = Enum.find(plugins, &match?({Oban.Plugins.Cron, _}, &1))
      assert {"*/10 * * * *", QualityCheckDispatcherWorker} in crontab
    end

    test "enqueues only due items, at most 50, ordered oldest download first", %{source: source} do
      _not_due =
        due_item(source, %{
          uploaded_at: now_minus(40, :minutes),
          media_downloaded_at: now_minus(20, :minutes)
        })

      items =
        for i <- 1..52 do
          due_item(source, %{
            uploaded_at: now_minus(130 - i, :minutes),
            media_downloaded_at: now_minus(130 - i, :minutes)
          })
        end

      assert :ok = perform_job(QualityCheckDispatcherWorker, %{})

      enqueued_ids =
        all_enqueued(worker: QualityCheckWorker)
        |> Enum.map(& &1.args["id"])
        |> MapSet.new()

      assert MapSet.size(enqueued_ids) == 50

      expected_oldest_50 =
        items
        |> Enum.take(50)
        |> Enum.map(& &1.id)
        |> MapSet.new()

      assert enqueued_ids == expected_oldest_50
    end

    test "does nothing while legacy migration review is pending", %{source: source} do
      _item = due_item(source, %{video_height: 1080})
      Repo.delete_all(Record)
      Repo.insert!(%Record{provenance: "legacy_pinchflat", status: "pending_review"})

      assert :ok = perform_job(QualityCheckDispatcherWorker, %{})
      assert [] = all_enqueued(worker: QualityCheckWorker)
    end
  end

  describe "end-to-end quality check and redownload" do
    @tag :tmp_dir
    test "dispatches, checks, redownloads at higher height, and sets timestamps", %{
      source: source,
      tmp_dir: staging
    } do
      original_staging = Application.get_env(:pinchflat, :download_staging_directory)
      Application.put_env(:pinchflat, :download_staging_directory, staging)
      on_exit(fn -> Application.put_env(:pinchflat, :download_staging_directory, original_staging) end)

      stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 1_000_000_000} end)
      stub(UserScriptRunnerMock, :run, fn _event_type, _data -> {:ok, "", 0} end)
      stub(HTTPClientMock, :get, fn _url, _headers, _opts -> {:ok, ""} end)

      item =
        due_item(source, %{
          video_height: 1080,
          media_filepath: "/tmp/test/media/original-#{System.unique_integer([:positive])}.mp4"
        })

      assert :ok = perform_job(QualityCheckDispatcherWorker, %{})
      assert [check_job] = all_enqueued(worker: QualityCheckWorker, args: %{"id" => item.id})

      expect(YtDlpRunnerMock, :run, fn _url, :check_formats, _opts, _template, _addl ->
        formats = [%{"height" => 1080, "vcodec" => "avc1"}, %{"height" => 2160, "vcodec" => "vp9"}]
        {:ok, Phoenix.json_library().encode!(%{"formats" => formats, "height" => 2160})}
      end)

      assert :ok = perform_job(QualityCheckWorker, check_job.args)
      assert [download_job] = all_enqueued(worker: MediaDownloadWorker, args: %{"id" => item.id})
      assert download_job.args["quality_upgrade?"] == true

      relative_path = "upgraded-#{item.id}/video.mp4"

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_downloadable_status, _opts, _template, _addl ->
          {:ok, "{}"}

        _url, :download, opts, _template, _addl ->
          [stage] = File.ls!(staging)
          staged_home = Path.join(staging, stage)
          assert String.starts_with?(Keyword.fetch!(opts, :output), staged_home <> "/")
          staged_file = Path.join(staged_home, relative_path)
          File.mkdir_p!(Path.dirname(staged_file))
          File.write!(staged_file, "upgraded 4k video")

          metadata =
            render_parsed_metadata(:media_metadata)
            |> Map.drop(["upload_date", "timestamp", "thumbnails", "infojson_filename", "requested_subtitles"])
            |> Map.merge(%{
              "id" => item.media_id,
              "original_url" => item.original_url,
              "filepath" => staged_file,
              "height" => 2160,
              "vcodec" => "vp09.00.51.08",
              "acodec" => "opus"
            })

          {:ok, Jason.encode!(metadata)}

        _url, :download_thumbnail, _opts, _template, _addl ->
          {:ok, ""}
      end)

      assert :ok = perform_job(MediaDownloadWorker, download_job.args)

      updated = Repo.reload!(item)
      assert updated.video_height == 2160
      assert %DateTime{} = updated.media_redownloaded_at
      assert %DateTime{} = updated.quality_checked_at
    end
  end

  defp due_item(source, attrs) do
    defaults = %{
      source_id: source.id,
      uploaded_at: now_minus(45, :minutes),
      media_downloaded_at: now_minus(35, :minutes),
      media_filepath: "/tmp/test/media/#{Ecto.UUID.generate()}.mp4",
      quality_checked_at: nil
    }

    media_item_fixture(Map.merge(defaults, attrs))
  end
end
