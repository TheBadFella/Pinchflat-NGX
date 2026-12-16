defmodule Pinchflat.Downloading.IndexCutoffDownloadGateTest do
  @moduledoc false

  # Issue #417, round 2: a channel source with an Indexing Cutoff Date kept
  # downloading videos published before it once they were already in the
  # database, for example after deleting a file without preventing re-download.
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Media
  alias Pinchflat.Media.MediaQuery
  alias Pinchflat.Downloading.DownloadingHelpers
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.FastIndexing.FastIndexingHelpers

  setup do
    stub(YtDlpRunnerMock, :run, fn _url, _action, _opts, _ot, _addl -> {:ok, ""} end)
    stub(UserScriptRunnerMock, :run, fn _event, _data -> {:ok, "", 0} end)
    stub(AppriseRunnerMock, :run, fn _, _ -> {:ok, ""} end)

    today = Date.utc_today()
    three_days_ago = DateTime.add(DateTime.utc_now(), -3, :day)

    source = source_fixture(%{collection_type: "channel", fast_index: true, index_cutoff_date: today})
    item = media_item_with_attachments(%{source_id: source.id, uploaded_at: three_days_ago})

    {:ok, source: source, item: item, today: today, three_days_ago: three_days_ago}
  end

  describe "reporter scenario: delete without preventing re-download, then index" do
    test "Fast Indexing does not queue the deleted pre-cutoff video again", %{source: source, item: item} do
      {:ok, deleted} = Media.delete_media_files(item, %{prevent_download: false})
      assert is_nil(deleted.media_filepath)

      expect(HTTPClientMock, :get, fn _url -> {:ok, "<yt:videoId>#{item.media_id}</yt:videoId>"} end)
      FastIndexingHelpers.index_and_kickoff_downloads(source)

      refute Media.pending_download?(Repo.reload!(deleted))
      refute_enqueued(worker: MediaDownloadWorker, args: %{"id" => item.id})
    end

    test "the full index's download step does not queue it either", %{source: source, item: item} do
      {:ok, _deleted} = Media.delete_media_files(item, %{prevent_download: false})

      DownloadingHelpers.enqueue_pending_download_tasks(source)

      refute_enqueued(worker: MediaDownloadWorker, args: %{"id" => item.id})
    end

    test "without an Indexing Cutoff Date the deleted video is queued again", %{source: source, item: item} do
      {:ok, _deleted} = Media.delete_media_files(item, %{prevent_download: false})
      {:ok, source} = Pinchflat.Sources.update_source(source, %{index_cutoff_date: nil})

      DownloadingHelpers.enqueue_pending_download_tasks(source)

      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => item.id})
    end
  end

  describe "items already indexed before the cutoff was set" do
    test "an undownloaded item published before the cutoff is not pending", %{source: source, three_days_ago: old} do
      item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: old})

      refute Media.pending_download?(item)
    end

    test "an item published on the cutoff date is still pending", %{source: source} do
      item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: DateTime.utc_now()})

      assert Media.pending_download?(item)
    end

    test "the Excluded tab names the Indexing cutoff", %{source: source, three_days_ago: old} do
      item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: old})

      reason =
        MediaQuery.new()
        |> MediaQuery.require_assoc(:media_profile)
        |> where([mi], mi.id == ^item.id)
        |> select(^MediaQuery.exclusion_reason())
        |> Repo.one()

      assert reason == "Indexing cutoff"
    end
  end

  describe "what the Indexing Cutoff Date must not do" do
    test "downloaded pre-cutoff files are not made deletable", %{source: source, item: item} do
      deletable_ids =
        MediaQuery.new()
        |> MediaQuery.require_assoc(:source)
        |> where(^MediaQuery.for_source(source))
        |> where(^MediaQuery.deletable_based_on_source_cutoff())
        |> select([mi], mi.id)
        |> Repo.all()

      refute item.id in deletable_ids
    end

    test "a forced download of a pre-cutoff item is still accepted", %{item: item} do
      {:ok, deleted} = Media.delete_media_files(item, %{prevent_download: false})

      assert {:ok, _job} = MediaDownloadWorker.kickoff_with_task(deleted, %{force: true})
      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => item.id, "force" => true})
    end

    test "playlist sources ignore the Indexing Cutoff Date", %{three_days_ago: old} do
      source = source_fixture(%{collection_type: "playlist"})
      {:ok, source} = source |> Ecto.Changeset.change(index_cutoff_date: Date.utc_today()) |> Repo.update()
      item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: old})

      assert Media.pending_download?(item)
    end
  end
end
