defmodule Pinchflat.SlowIndexing.MediaCollectionIndexingWorkerTest do
  use Pinchflat.DataCase

  import Pinchflat.TasksFixtures
  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Tasks
  alias Pinchflat.Settings
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Sources.Source
  alias Pinchflat.FastIndexing.FastIndexingWorker
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.SlowIndexing.MediaCollectionIndexingWorker

  describe "kickoff_with_task/3" do
    setup do
      source = source_fixture(index_frequency_minutes: 10)

      {:ok, %{source: source}}
    end

    test "starts the worker", %{source: source} do
      assert [] = all_enqueued(worker: MediaCollectionIndexingWorker)
      assert {:ok, _} = MediaCollectionIndexingWorker.kickoff_with_task(source)
      assert [_] = all_enqueued(worker: MediaCollectionIndexingWorker)
    end

    test "attaches a task", %{source: source} do
      assert {:ok, task} = MediaCollectionIndexingWorker.kickoff_with_task(source)
      assert task.source_id == source.id
    end

    test "can be called with additional job arguments", %{source: source} do
      job_args = %{"force" => true}

      assert {:ok, _} = MediaCollectionIndexingWorker.kickoff_with_task(source, job_args)

      assert_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id, "force" => true})
    end

    test "can be called with additional job options", %{source: source} do
      job_opts = [max_attempts: 5]

      assert {:ok, _} = MediaCollectionIndexingWorker.kickoff_with_task(source, %{}, job_opts)

      [job] = all_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})
      assert job.max_attempts == 5
    end
  end

  describe "perform/1" do
    setup do
      stub(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts -> {:ok, ""} end)

      stub(AppriseRunnerMock, :run, fn _, _ -> {:ok, ""} end)

      :ok
    end

    test "indexes the source if it should be indexed" do
      expect(YtDlpRunnerMock, :run, 3, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, ""}
      end)

      source = source_fixture(index_frequency_minutes: 10)

      perform_job(MediaCollectionIndexingWorker, %{id: source.id})
    end

    test "indexes the source no matter what if the source has never been indexed before" do
      expect(YtDlpRunnerMock, :run, 3, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, ""}
      end)

      source = source_fixture(index_frequency_minutes: 0, last_indexed_at: nil)

      perform_job(MediaCollectionIndexingWorker, %{id: source.id})
    end

    test "completes and reschedules when the channel's Videos tab is missing" do
      profile =
        Pinchflat.ProfilesFixtures.media_profile_fixture(%{shorts_behaviour: :exclude, livestream_behaviour: :exclude})

      source =
        source_fixture(
          media_profile_id: profile.id,
          original_url: "https://www.youtube.com/@empty-channel/videos",
          index_frequency_minutes: 60,
          last_indexed_at: nil,
          fast_index: false
        )

      expect(YtDlpRunnerMock, :run, fn url, :get_media_attributes_for_collection, _opts, _template, _runner_opts ->
        assert url == source.original_url
        {:error, "ERROR: [youtube:tab] UCfixture: This channel does not have a videos tab\n", 1}
      end)

      assert {:ok, next_task} = perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      source = source |> Repo.reload!() |> Repo.preload(:media_items)
      assert source.last_indexed_at
      assert source.enabled
      assert source.media_items == []
      refute_enqueued(worker: MediaDownloadWorker)

      next_job = Repo.get!(Oban.Job, next_task.job_id)
      assert next_job.args["id"] == source.id
      assert DateTime.diff(next_job.scheduled_at, source.last_indexed_at) in 3599..3601
    end

    test "indexes the source no matter what if the 'force' arg is passed" do
      expect(YtDlpRunnerMock, :run, 3, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, ""}
      end)

      source = source_fixture(index_frequency_minutes: 0, last_indexed_at: DateTime.utc_now())

      perform_job(MediaCollectionIndexingWorker, %{id: source.id, force: true})
    end

    test "doesn't use a download archive if the index has been forced" do
      expect(YtDlpRunnerMock, :run, 3, fn _url, :get_media_attributes_for_collection, opts, _ot, _addl_opts ->
        refute :break_on_existing in opts
        refute Keyword.has_key?(opts, :download_archive)

        {:ok, ""}
      end)

      source =
        source_fixture(collection_type: :channel, index_frequency_minutes: 0, last_indexed_at: DateTime.utc_now())

      perform_job(MediaCollectionIndexingWorker, %{id: source.id, force: true})
    end

    test "stops a channel tab crawl at the download cutoff date without an indexing cutoff" do
      download_cutoff = Date.utc_today() |> Date.add(-30)

      source =
        source_fixture(%{
          original_url: "https://www.youtube.com/@fixture/videos",
          index_cutoff_date: nil,
          download_cutoff_date: download_cutoff,
          index_frequency_minutes: 0,
          last_indexed_at: nil,
          download_media: false
        })

      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, opts, template, _runner_opts ->
        filepath = Pinchflat.Utils.FilesystemUtils.generate_metadata_tmpfile(:json)
        on_exit(fn -> File.rm(filepath) end)

        args =
          ["test/support/scripts/index_cutoff_fixture.py"] ++
            Pinchflat.Utils.CliUtils.parse_options(opts) ++ ["--print-to-file", template, filepath]

        {output, 0} = System.cmd("python3", args)
        assert %{"visited" => ["undated", "recent", "old"], "status" => 101} = Jason.decode!(output)

        File.read(filepath)
      end)

      assert :ok = perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      assert Repo.reload!(source).last_indexed_at

      saved_media_ids =
        source
        |> Repo.reload!()
        |> Repo.preload(:media_items)
        |> Map.fetch!(:media_items)
        |> Enum.map(& &1.media_id)
        |> Enum.sort()

      assert saved_media_ids == ["recent", "undated"]
    end

    test "finishes Watch Later indexing when an existing video becomes a dateless private placeholder" do
      source =
        source_fixture(
          collection_type: :playlist,
          collection_id: "WL",
          original_url: "https://www.youtube.com/playlist?list=WL",
          cookie_behaviour: :all_operations,
          fast_index: false,
          index_frequency_minutes: 0
        )

      existing = media_item_fixture(source_id: source.id, media_id: "18oBKaB5hgg", title: "Previously public video")
      assert {:ok, task} = MediaCollectionIndexingWorker.kickoff_with_task(source, %{"force" => true})
      job = Repo.get!(Oban.Job, task.job_id)

      entries = [
        %{
          "id" => "public-before",
          "title" => "Before the private video",
          "upload_date" => "20261201",
          "original_url" => "https://www.youtube.com/watch?v=public-before",
          "filename" => "/tmp/test/media/before.mp4"
        },
        %{
          "id" => existing.media_id,
          "title" => "youtube video ##{existing.media_id}",
          "original_url" => existing.original_url,
          "playlist_index" => 2,
          "filename" => "/tmp/test/media/private.mp4"
        },
        %{
          "id" => "new-private",
          "title" => "youtube video #new-private",
          "original_url" => "https://www.youtube.com/watch?v=new-private",
          "playlist_index" => 3,
          "filename" => "/tmp/test/media/new-private.mp4"
        },
        %{
          "id" => "public-after",
          "title" => "After the private videos",
          "upload_date" => "20261202",
          "original_url" => "https://www.youtube.com/watch?v=public-after",
          "filename" => "/tmp/test/media/after.mp4"
        }
      ]

      expect(YtDlpRunnerMock, :run, fn url, :get_media_attributes_for_collection, _opts, _template, runner_opts ->
        assert url == source.original_url
        assert runner_opts[:use_cookies]
        assert Repo.reload!(task).progress_status == "Reading collection"
        output = Enum.map_join(entries, "\n", &Jason.encode!/1) <> "\n"
        File.write!(Keyword.fetch!(runner_opts, :output_filepath), output)

        # Prove the file follower reaches the later entry before the final output is returned.
        assert Enum.any?(1..100, fn _ ->
                 if Repo.get_by(MediaItem, source_id: source.id, media_id: "public-after") do
                   true
                 else
                   Process.sleep(10)
                   false
                 end
               end)

        assert Repo.reload!(task).progress_status == "Reading collection (1 entry read)"

        {:ok, output}
      end)

      assert :ok = MediaCollectionIndexingWorker.perform(job)
      assert Repo.reload!(task).progress_status =~ "Saving"
      assert %DateTime{} = Repo.reload!(source).last_indexed_at

      preserved = Repo.reload!(existing)
      assert preserved.title == existing.title
      assert preserved.uploaded_at == existing.uploaded_at
      assert preserved.media_filepath == existing.media_filepath
      refute Repo.get_by(MediaItem, source_id: source.id, media_id: "new-private")

      for {media_id, filename} <- [{"public-before", "before.mp4"}, {"public-after", "after.mp4"}] do
        item = Repo.get_by!(MediaItem, source_id: source.id, media_id: media_id)
        assert item.predicted_media_filepath == "/tmp/test/media/#{filename}"
        assert_enqueued(worker: MediaDownloadWorker, args: %{id: item.id})
      end

      refute_enqueued(worker: MediaDownloadWorker, args: %{id: existing.id})
    end

    test "does not do any indexing if the source has been indexed and shouldn't be rescheduled" do
      expect(YtDlpRunnerMock, :run, 0, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, ""}
      end)

      source = source_fixture(index_frequency_minutes: -1, last_indexed_at: DateTime.utc_now())

      perform_job(MediaCollectionIndexingWorker, %{id: source.id})
    end

    test "does not reschedule if the source shouldn't be indexed" do
      stub(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts -> {:ok, ""} end)

      source = source_fixture(index_frequency_minutes: -1)
      perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      refute_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})
    end

    test "kicks off a download job for each pending media item" do
      expect(YtDlpRunnerMock, :run, 3, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, source_attributes_return_fixture()}
      end)

      source = source_fixture(index_frequency_minutes: 10)
      perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      assert length(all_enqueued(worker: MediaDownloadWorker)) == 3
    end

    test "does not enqueue duplicate downloads for single video sources" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, opts, _ot, addl_opts ->
        assert :no_playlist in opts

        output =
          Phoenix.json_library().encode!(%{
            id: "single-video-1",
            title: "One-Off Video",
            original_url: "https://example.com/video1",
            live_status: "not_live",
            description: "desc1",
            aspect_ratio: 1.67,
            duration: 12.34,
            upload_date: Date.utc_today() |> Calendar.strftime("%Y%m%d")
          })

        output_filepath = Keyword.fetch!(addl_opts, :output_filepath)
        File.write!(output_filepath, output <> "\n")
        Process.sleep(50)

        {:ok, output}
      end)

      source =
        source_fixture(
          collection_type: :video,
          original_url: "https://www.youtube.com/watch?v=72maj9FLQZI",
          index_frequency_minutes: 0,
          last_indexed_at: nil
        )

      perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      assert length(all_enqueued(worker: MediaDownloadWorker)) == 1
    end

    test "starts a job for any pending media item even if it's from another run" do
      expect(YtDlpRunnerMock, :run, 3, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, source_attributes_return_fixture()}
      end)

      source = source_fixture(index_frequency_minutes: 10)
      media_item_fixture(%{source_id: source.id, media_filepath: nil})
      perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      assert length(all_enqueued(worker: MediaDownloadWorker)) == 4
    end

    test "does not kick off a job for media items that could not be saved" do
      expect(YtDlpRunnerMock, :run, 3, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, source_attributes_return_fixture()}
      end)

      source = source_fixture(index_frequency_minutes: 10)
      media_item_fixture(%{source_id: source.id, media_filepath: nil, media_id: "video1"})
      perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      # Only 3 jobs should be enqueued, since the first video is a duplicate
      assert length(all_enqueued(worker: MediaDownloadWorker))
    end

    test "reschedules the job based on the index frequency" do
      source = source_fixture(index_frequency_minutes: 10)
      perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      assert_enqueued(
        worker: MediaCollectionIndexingWorker,
        args: %{"id" => source.id},
        scheduled_at: now_plus(source.index_frequency_minutes, :minutes)
      )
    end

    test "reschedules even though the current job is still executing" do
      source = source_fixture(index_frequency_minutes: 10)

      # The worker dedupes against the :incomplete states (which include :executing).
      # Simulate the real Oban executor by leaving the current job in the :executing
      # state while perform/1 runs - the reschedule must not see it as a duplicate of
      # its own successor and silently skip rescheduling.
      {:ok, job} = Oban.insert(MediaCollectionIndexingWorker.new(%{id: source.id}))
      Repo.update!(Ecto.Changeset.change(job, state: "executing"))

      perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      assert_enqueued(
        worker: MediaCollectionIndexingWorker,
        args: %{"id" => source.id},
        scheduled_at: now_plus(source.index_frequency_minutes, :minutes)
      )
    end

    test "creates a task for the rescheduled job" do
      source = source_fixture(index_frequency_minutes: 10)

      task_count_fetcher = fn ->
        Enum.count(Tasks.list_tasks_for(source, "MediaCollectionIndexingWorker"))
      end

      assert_changed([from: 0, to: 1], task_count_fetcher, fn ->
        perform_job(MediaCollectionIndexingWorker, %{id: source.id})
      end)
    end

    test "creates a future task for fast indexing if appropriate" do
      source = source_fixture(index_frequency_minutes: 10, fast_index: true)
      perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      assert_enqueued(
        worker: FastIndexingWorker,
        args: %{"id" => source.id},
        scheduled_at: now_plus(Source.fast_index_frequency(), :minutes)
      )
    end

    test "deletes existing fast indexing tasks if a new one is created" do
      source = source_fixture(index_frequency_minutes: 10, fast_index: true)
      {:ok, job} = Oban.insert(FastIndexingWorker.new(%{"id" => source.id}))
      task = task_fixture(source_id: source.id, job_id: job.id)

      perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(task) end
    end

    test "does not create a task for fast indexing otherwise" do
      source = source_fixture(index_frequency_minutes: 10, fast_index: false)
      perform_job(MediaCollectionIndexingWorker, %{id: source.id})

      refute_enqueued(worker: FastIndexingWorker)
    end

    test "creates the basic media_item records" do
      expect(YtDlpRunnerMock, :run, 3, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, source_attributes_return_fixture()}
      end)

      source = source_fixture(index_frequency_minutes: 10)

      media_item_fetcher = fn ->
        source
        |> Repo.preload(:media_items)
        |> Map.get(:media_items)
        |> Enum.map(fn media_item -> media_item.media_id end)
      end

      assert_changed([from: [], to: ["video1", "video2", "video3"]], media_item_fetcher, fn ->
        perform_job(MediaCollectionIndexingWorker, %{id: source.id})
      end)
    end

    test "does not blow up if the record doesn't exist" do
      assert :ok = perform_job(MediaCollectionIndexingWorker, %{id: 0})
    end
  end

  describe "perform/1 when testing apprise notifications" do
    setup do
      Settings.set(apprise_server: "server_1")

      :ok
    end

    test "includes new titles once and does not notify again on a repeated scan" do
      Settings.set(notification_include_video_titles: true)
      source = source_fixture()

      expect(YtDlpRunnerMock, :run, 6, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, source_attributes_return_fixture()}
      end)

      expect(AppriseRunnerMock, :run, fn "server_1", opts ->
        assert opts[:body] ==
                 "Found 3 new media item(s) for #{source.custom_name}. Downloading them now\n\n" <>
                   "- Video 1\n- Video 2\n- Video 3"

        {:ok, ""}
      end)

      perform_job(MediaCollectionIndexingWorker, %{id: source.id})
      perform_job(MediaCollectionIndexingWorker, %{id: source.id, force: true})
    end

    test "sends a notification if new media was found" do
      source = source_fixture()

      expect(YtDlpRunnerMock, :run, 3, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, source_attributes_return_fixture()}
      end)

      expect(AppriseRunnerMock, :run, fn servers, opts ->
        assert "server_1" = servers
        assert is_binary(Keyword.get(opts, :title))
        assert is_binary(Keyword.get(opts, :body))

        {:ok, ""}
      end)

      perform_job(MediaCollectionIndexingWorker, %{id: source.id})
    end
  end

  describe "perform/1 with playlist_filter_mode: :include" do
    test "refreshes memberships and enqueues only videos in selected playlists" do
      stub(AppriseRunnerMock, :run, fn _, _ -> {:ok, ""} end)
      profile = Pinchflat.ProfilesFixtures.media_profile_fixture()
      channel_id = "UCinclude12345678901234"
      channel_url = "https://www.youtube.com/channel/#{channel_id}"
      today = Date.utc_today() |> Calendar.strftime("%Y%m%d")

      expect(YtDlpRunnerMock, :run, fn ^channel_url, :get_source_details, _opts, _ot, _addl ->
        {:ok,
         Jason.encode!(%{
           channel: "Include Channel",
           channel_id: channel_id,
           playlist_id: channel_id,
           playlist_title: "Include Channel - videos"
         })}
      end)

      assert {:ok, source} =
               Pinchflat.Sources.create_source(
                 %{
                   "original_url" => channel_url,
                   "media_profile_id" => profile.id,
                   "custom_name" => "Include Channel",
                   "playlist_filter_mode" => "include",
                   "excluded_playlist_ids" => ["PLkeep"]
                 },
                 run_post_commit_tasks: false
               )

      refute source.playlist_exclusions_synced

      expect(YtDlpRunnerMock, :run, fn
        "https://www.youtube.com/playlist?list=PLkeep", :get_playlist_memberships, _opts, "%(.{id})j", _addl ->
          {:ok, Jason.encode!(%{"id" => "vid_included"})}
      end)

      stub(YtDlpRunnerMock, :run, fn
        url, :get_media_attributes_for_collection, _opts, _ot, _addl ->
          if String.ends_with?(url, "/videos") do
            entries =
              [
                %{
                  id: "vid_included",
                  title: "Included Video",
                  original_url: "https://example.com/vid_included",
                  live_status: "not_live",
                  description: "included",
                  aspect_ratio: 1.77,
                  duration: 120,
                  upload_date: today
                },
                %{
                  id: "vid_other_pl",
                  title: "Other Playlist Video",
                  original_url: "https://example.com/vid_other_pl",
                  live_status: "not_live",
                  description: "other",
                  aspect_ratio: 1.77,
                  duration: 120,
                  upload_date: today
                },
                %{
                  id: "vid_none",
                  title: "Standalone Video",
                  original_url: "https://example.com/vid_none",
                  live_status: "not_live",
                  description: "none",
                  aspect_ratio: 1.77,
                  duration: 120,
                  upload_date: today
                }
              ]
              |> Enum.map_join("\n", &Jason.encode!/1)

            {:ok, entries}
          else
            {:ok, ""}
          end
      end)

      assert {:ok, _} = perform_job(MediaCollectionIndexingWorker, %{id: source.id})
      assert Repo.reload!(source).playlist_exclusions_synced

      enqueued_ids =
        all_enqueued(worker: MediaDownloadWorker)
        |> Enum.map(& &1.args["id"])

      included_item = Repo.get_by!(Pinchflat.Media.MediaItem, source_id: source.id, media_id: "vid_included")
      assert enqueued_ids == [included_item.id]
    end
  end
end
