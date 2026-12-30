defmodule Pinchflat.FastIndexing.FastIndexingWorkerTest do
  use Pinchflat.DataCase

  import ExUnit.CaptureLog
  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.FastIndexing.FastIndexingWorker
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Settings
  alias Pinchflat.Sources.Source

  describe "kickoff_with_task/2" do
    test "uses the source's fast index frequency and reschedules when it changes" do
      expect(HTTPClientMock, :get, fn _url -> {:ok, ""} end)
      source = source_fixture(%{fast_index: true, fast_index_frequency_minutes: 180})

      perform_job(FastIndexingWorker, %{id: source.id})

      assert_enqueued(worker: FastIndexingWorker, args: %{"id" => source.id}, scheduled_at: now_plus(180, :minutes))

      assert {:ok, _} = Pinchflat.Sources.update_source(source, %{fast_index_frequency_minutes: 60})
      assert [%{scheduled_at: scheduled_at}] = all_enqueued(worker: FastIndexingWorker)
      assert DateTime.diff(scheduled_at, DateTime.utc_now()) <= 5
      assert {:error, _} = Pinchflat.Sources.update_source(source, %{fast_index_frequency_minutes: 1})
    end

    test "starts the worker" do
      source = source_fixture(fast_index: true)

      assert [] = all_enqueued(worker: FastIndexingWorker)
      assert {:ok, _} = FastIndexingWorker.kickoff_with_task(source)
      assert [_] = all_enqueued(worker: FastIndexingWorker)
    end

    test "attaches a task" do
      source = source_fixture(fast_index: true)

      assert {:ok, task} = FastIndexingWorker.kickoff_with_task(source)
      assert task.source_id == source.id
    end
  end

  describe "perform/1" do
    test "calls out to Youtube RSS if enabled" do
      expect(HTTPClientMock, :get, fn _url -> {:ok, ""} end)
      source = source_fixture(fast_index: true)

      perform_job(FastIndexingWorker, %{id: source.id})
    end

    test "reschedules itself if fast indexing is enabled" do
      expect(HTTPClientMock, :get, fn _url -> {:ok, ""} end)
      source = source_fixture(fast_index: true)
      perform_job(FastIndexingWorker, %{id: source.id})

      assert_enqueued(
        worker: FastIndexingWorker,
        args: %{"id" => source.id},
        scheduled_at: now_plus(10, :minutes)
      )
    end

    test "does not reschedule if that would create a duplicate job" do
      stub(HTTPClientMock, :get, fn _url -> {:ok, ""} end)
      source = source_fixture(fast_index: true)

      perform_job(FastIndexingWorker, %{id: source.id})
      perform_job(FastIndexingWorker, %{id: source.id})

      assert [_] = all_enqueued(worker: FastIndexingWorker)
    end

    test "reschedules even though the current job is still executing" do
      expect(HTTPClientMock, :get, fn _url -> {:ok, ""} end)
      source = source_fixture(fast_index: true)

      # The worker dedupes against the :incomplete states (which include :executing).
      # Simulate the real Oban executor by leaving the current job in the :executing
      # state while perform/1 runs - the reschedule must not see it as a duplicate of
      # its own successor and silently skip rescheduling.
      {:ok, job} = Oban.insert(FastIndexingWorker.new(%{id: source.id}))
      Repo.update!(Ecto.Changeset.change(job, state: "executing"))

      perform_job(FastIndexingWorker, %{id: source.id})

      assert_enqueued(
        worker: FastIndexingWorker,
        args: %{"id" => source.id},
        scheduled_at: now_plus(10, :minutes)
      )
    end

    test "does not call out to Youtube RSS if disabled" do
      expect(HTTPClientMock, :get, 0, fn _url -> {:ok, ""} end)
      source = source_fixture(fast_index: false)

      perform_job(FastIndexingWorker, %{id: source.id})
    end

    test "does not reschedule itself if fast indexing is disabled" do
      source = source_fixture(fast_index: false)
      perform_job(FastIndexingWorker, %{id: source.id})

      refute_enqueued(worker: FastIndexingWorker, args: %{"id" => source.id})
    end

    test "does not blow up if the record doesn't exist" do
      assert :ok = perform_job(FastIndexingWorker, %{id: 0})
    end

    test "does not index or enqueue downloads for videos published before index_cutoff_date via YouTube API" do
      Settings.set(youtube_api_key: "test_key")

      source =
        source_fixture(
          collection_id: "UC_cutoff_channel",
          collection_type: :channel,
          fast_index: true,
          download_media: true,
          index_cutoff_date: ~D[2026-12-01],
          download_cutoff_date: nil,
          download_cutoff_days: nil
        )

      expect(HTTPClientMock, :get, fn url, _headers ->
        assert url =~ "https://youtube.googleapis.com/youtube/v3/playlistItems"
        assert url =~ "playlistId=UU_cutoff_channel"

        {:ok,
         Jason.encode!(%{
           "items" => [
             %{"contentDetails" => %{"videoId" => "recent_vid", "videoPublishedAt" => "2026-12-05T12:00:00Z"}},
             %{"contentDetails" => %{"videoId" => "old_vid", "videoPublishedAt" => "2026-11-20T12:00:00Z"}}
           ]
         })}
      end)

      expect(YtDlpRunnerMock, :run, 1, fn url, :get_media_attributes, _opts, _ot, _addl ->
        assert String.ends_with?(url, "recent_vid")

        {:ok,
         media_attributes_return_fixture(%{
           id: "recent_vid",
           title: "Recent Video",
           upload_date: "20261205",
           timestamp: DateTime.to_unix(~U[2026-12-05 12:00:00Z])
         })}
      end)

      stub(AppriseRunnerMock, :run, fn _server, _opts -> {:ok, ""} end)

      perform_job(FastIndexingWorker, %{id: source.id})

      recent_item = Repo.get_by!(MediaItem, source_id: source.id, media_id: "recent_vid")
      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => recent_item.id})

      assert [%{args: %{"id" => enqueued_id}}] = all_enqueued(worker: MediaDownloadWorker)
      assert enqueued_id == recent_item.id
      assert is_nil(Repo.get_by(MediaItem, source_id: source.id, media_id: "old_vid"))
    end

    test "does not index or enqueue downloads for videos published before index_cutoff_date via RSS" do
      Settings.set(youtube_api_key: nil)

      source =
        source_fixture(
          collection_id: "UC_rss_cutoff_channel",
          collection_type: :channel,
          fast_index: true,
          download_media: true,
          index_cutoff_date: ~D[2026-12-01],
          download_cutoff_date: nil,
          download_cutoff_days: nil
        )

      rss_xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns="http://www.w3.org/2005/Atom">
        <published>2015-01-01T00:00:00+00:00</published>
        <entry>
          <yt:videoId>recent_vid</yt:videoId>
          <published>2026-12-05T12:00:00+00:00</published>
        </entry>
        <entry>
          <yt:videoId>old_vid</yt:videoId>
          <published>2026-11-20T12:00:00+00:00</published>
        </entry>
      </feed>
      """

      expect(HTTPClientMock, :get, fn url ->
        assert url == "https://www.youtube.com/feeds/videos.xml?channel_id=UC_rss_cutoff_channel"
        {:ok, rss_xml}
      end)

      expect(YtDlpRunnerMock, :run, 1, fn url, :get_media_attributes, _opts, _ot, _addl ->
        assert String.ends_with?(url, "recent_vid")

        {:ok,
         media_attributes_return_fixture(%{
           id: "recent_vid",
           title: "Recent Video",
           upload_date: "20261205",
           timestamp: DateTime.to_unix(~U[2026-12-05 12:00:00Z])
         })}
      end)

      stub(AppriseRunnerMock, :run, fn _server, _opts -> {:ok, ""} end)

      perform_job(FastIndexingWorker, %{id: source.id})

      recent_item = Repo.get_by!(MediaItem, source_id: source.id, media_id: "recent_vid")
      assert [%{args: %{"id" => enqueued_id}}] = all_enqueued(worker: MediaDownloadWorker)
      assert enqueued_id == recent_item.id
      assert is_nil(Repo.get_by(MediaItem, source_id: source.id, media_id: "old_vid"))
    end

    test "skips inserting pre-cutoff video via backstop when API item lacks videoPublishedAt" do
      Settings.set(youtube_api_key: "test_key")

      source =
        source_fixture(
          collection_id: "UC_backstop_channel",
          collection_type: :channel,
          fast_index: true,
          download_media: true,
          index_cutoff_date: ~D[2026-12-01],
          download_cutoff_date: nil,
          download_cutoff_days: nil
        )

      expect(HTTPClientMock, :get, fn _url, _headers ->
        {:ok,
         Jason.encode!(%{
           "items" => [
             %{"contentDetails" => %{"videoId" => "old_undated_vid"}}
           ]
         })}
      end)

      expect(YtDlpRunnerMock, :run, 1, fn url, :get_media_attributes, _opts, _ot, _addl ->
        assert String.ends_with?(url, "old_undated_vid")

        {:ok,
         media_attributes_return_fixture(%{
           id: "old_undated_vid",
           title: "Old Undated Video",
           upload_date: "20261120",
           timestamp: nil
         })}
      end)

      stub(AppriseRunnerMock, :run, fn _server, _opts -> {:ok, ""} end)

      log =
        capture_log(fn ->
          perform_job(FastIndexingWorker, %{id: source.id})
        end)

      assert is_nil(Repo.get_by(MediaItem, source_id: source.id, media_id: "old_undated_vid"))
      assert [] = all_enqueued(worker: MediaDownloadWorker)
      refute log =~ "[warning]"
      refute log =~ "[error]"
    end

    test "still indexes pre-cutoff videos for playlist sources with index_cutoff_date set" do
      Settings.set(youtube_api_key: "test_key")

      source =
        source_fixture(
          collection_id: "PL_cutoff_playlist",
          collection_type: :playlist,
          fast_index: true,
          download_media: true,
          index_cutoff_date: ~D[2026-12-01],
          download_cutoff_date: nil,
          download_cutoff_days: nil
        )

      expect(HTTPClientMock, :get, fn _url, _headers ->
        {:ok,
         Jason.encode!(%{
           "items" => [
             %{"contentDetails" => %{"videoId" => "recent_vid", "videoPublishedAt" => "2026-12-05T12:00:00Z"}},
             %{"contentDetails" => %{"videoId" => "old_vid", "videoPublishedAt" => "2026-11-20T12:00:00Z"}}
           ]
         })}
      end)

      expect(YtDlpRunnerMock, :run, 2, fn url, :get_media_attributes, _opts, _ot, _addl ->
        cond do
          String.ends_with?(url, "recent_vid") ->
            {:ok,
             media_attributes_return_fixture(%{
               id: "recent_vid",
               title: "Recent Video",
               upload_date: "20261205",
               timestamp: DateTime.to_unix(~U[2026-12-05 12:00:00Z])
             })}

          String.ends_with?(url, "old_vid") ->
            {:ok,
             media_attributes_return_fixture(%{
               id: "old_vid",
               title: "Old Video",
               upload_date: "20261120",
               timestamp: DateTime.to_unix(~U[2026-11-20 12:00:00Z])
             })}
        end
      end)

      stub(AppriseRunnerMock, :run, fn _server, _opts -> {:ok, ""} end)

      perform_job(FastIndexingWorker, %{id: source.id})

      recent_item = Repo.get_by!(MediaItem, source_id: source.id, media_id: "recent_vid")
      old_item = Repo.get_by!(MediaItem, source_id: source.id, media_id: "old_vid")
      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => recent_item.id})
      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => old_item.id})
    end

    test "still indexes both recent and old videos when index_cutoff_date is nil" do
      Settings.set(youtube_api_key: "test_key")

      source =
        source_fixture(
          collection_id: "UC_no_cutoff_channel",
          collection_type: :channel,
          fast_index: true,
          download_media: true,
          index_cutoff_date: nil,
          download_cutoff_date: nil,
          download_cutoff_days: nil
        )

      expect(HTTPClientMock, :get, fn _url, _headers ->
        {:ok,
         Jason.encode!(%{
           "items" => [
             %{"contentDetails" => %{"videoId" => "recent_vid", "videoPublishedAt" => "2026-12-05T12:00:00Z"}},
             %{"contentDetails" => %{"videoId" => "old_vid", "videoPublishedAt" => "2026-11-20T12:00:00Z"}}
           ]
         })}
      end)

      expect(YtDlpRunnerMock, :run, 2, fn url, :get_media_attributes, _opts, _ot, _addl ->
        cond do
          String.ends_with?(url, "recent_vid") ->
            {:ok,
             media_attributes_return_fixture(%{
               id: "recent_vid",
               title: "Recent Video",
               upload_date: "20261205",
               timestamp: DateTime.to_unix(~U[2026-12-05 12:00:00Z])
             })}

          String.ends_with?(url, "old_vid") ->
            {:ok,
             media_attributes_return_fixture(%{
               id: "old_vid",
               title: "Old Video",
               upload_date: "20261120",
               timestamp: DateTime.to_unix(~U[2026-11-20 12:00:00Z])
             })}
        end
      end)

      stub(AppriseRunnerMock, :run, fn _server, _opts -> {:ok, ""} end)

      perform_job(FastIndexingWorker, %{id: source.id})

      recent_item = Repo.get_by!(MediaItem, source_id: source.id, media_id: "recent_vid")
      old_item = Repo.get_by!(MediaItem, source_id: source.id, media_id: "old_vid")
      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => recent_item.id})
      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => old_item.id})
    end
  end

  describe "perform/1 when testing notifications" do
    setup do
      Settings.set(apprise_server: "server_1")

      :ok
    end

    test "includes the newly found video title when enabled" do
      Settings.set(notification_include_video_titles: true)
      source = source_fixture(fast_index: true)
      metadata = render_metadata(:media_metadata)
      title = Jason.decode!(metadata)["title"]

      expect(HTTPClientMock, :get, fn _url -> {:ok, "<yt:videoId>test_1</yt:videoId>"} end)

      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes, _opts, _ot, _addl ->
        {:ok, metadata}
      end)

      expect(AppriseRunnerMock, :run, fn "server_1", opts ->
        assert opts[:body] =~ "\n\n- #{title}"
        {:ok, ""}
      end)

      perform_job(FastIndexingWorker, %{id: source.id})
    end

    test "sends a notification if new media was found" do
      source = source_fixture(fast_index: true)

      expect(HTTPClientMock, :get, fn _url -> {:ok, "<yt:videoId>test_1</yt:videoId>"} end)

      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes, _opts, _ot, _addl ->
        {:ok, render_metadata(:media_metadata)}
      end)

      expect(AppriseRunnerMock, :run, fn servers, opts ->
        assert "server_1" = servers
        assert is_binary(Keyword.get(opts, :title))
        assert is_binary(Keyword.get(opts, :body))

        {:ok, ""}
      end)

      perform_job(FastIndexingWorker, %{id: source.id})
    end

    test "doesn't send a notification if new media is not found" do
      source = source_fixture(fast_index: true)

      expect(HTTPClientMock, :get, fn _url -> {:ok, ""} end)
      expect(AppriseRunnerMock, :run, 0, fn _servers, _opts -> {:ok, ""} end)

      perform_job(FastIndexingWorker, %{id: source.id})
    end

    test "doesn't send a notification if the source doesn't download media" do
      source = source_fixture(fast_index: true, download_media: false)

      expect(HTTPClientMock, :get, fn _url -> {:ok, "<yt:videoId>test_1</yt:videoId>"} end)

      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes, _opts, _ot, _addl ->
        {:ok, render_metadata(:media_metadata)}
      end)

      expect(AppriseRunnerMock, :run, 0, fn _servers, _opts -> {:ok, ""} end)

      perform_job(FastIndexingWorker, %{id: source.id})
    end

    test "doesn't send a notification if the media isn't pending download" do
      source = source_fixture(fast_index: true, title_filter_regex: "foobar")

      expect(HTTPClientMock, :get, fn _url -> {:ok, "<yt:videoId>test_1</yt:videoId>"} end)

      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes, _opts, _ot, _addl ->
        {:ok, render_metadata(:media_metadata)}
      end)

      expect(AppriseRunnerMock, :run, 0, fn _servers, _opts -> {:ok, ""} end)

      perform_job(FastIndexingWorker, %{id: source.id})
    end
  end
end
