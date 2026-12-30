defmodule Pinchflat.Downloading.IndexCutoffDownloadEligibilityTest do
  @moduledoc false

  # Issue #509: the Indexing Cutoff Date only limits how far back indexing looks.
  # Whether an indexed video downloads is up to the Download Cutoff Date.
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Media
  alias Pinchflat.Downloading.DownloadingHelpers
  alias Pinchflat.Downloading.MediaDownloadWorker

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

  describe "an indexed video published before the Indexing Cutoff Date" do
    test "is queued by the full index's download step", %{source: source, item: item} do
      {:ok, _deleted} = Media.delete_media_files(item, %{prevent_download: false})

      DownloadingHelpers.enqueue_pending_download_tasks(source)

      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => item.id})
    end

    test "is pending", %{source: source, three_days_ago: old} do
      item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: old})

      assert Media.pending_download?(item)
    end

    test "is still held back by the Download Cutoff Date", %{source: source, three_days_ago: old, today: today} do
      {:ok, source} = Pinchflat.Sources.update_source(source, %{download_cutoff_date: today})
      item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: old})

      refute Media.pending_download?(item)
    end
  end
end
