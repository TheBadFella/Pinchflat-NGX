defmodule Pinchflat.Sources.ArchivedChannelTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures

  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Downloading.MediaRetentionWorker
  alias Pinchflat.FastIndexing.FastIndexingWorker
  alias Pinchflat.Media.LocalImport
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Metadata.SourceMetadataStorageWorker
  alias Pinchflat.Reconciliation
  alias Pinchflat.Reconciliation.ReconcileWorker
  alias Pinchflat.SlowIndexing.MediaCollectionIndexingWorker
  alias Pinchflat.Sources
  alias Pinchflat.Sources.SourceActions
  alias Pinchflat.YtDlp.CommandRunner

  @channel_id "UCarchive000000000000000"
  @video_id "Archive0001"

  test "imports and reconciles an unavailable channel without network jobs" do
    root = Path.join(System.tmp_dir!(), "archived-channel-#{System.unique_integer([:positive])}")
    extras = Path.join(root, "extras")
    File.mkdir_p!(extras)
    previous_media = Application.fetch_env!(:pinchflat, :media_directory)
    previous_extras = Application.fetch_env!(:pinchflat, :extras_directory)
    test_executable = Application.fetch_env!(:pinchflat, :yt_dlp_executable)
    Application.put_env(:pinchflat, :media_directory, root)
    Application.put_env(:pinchflat, :extras_directory, extras)
    Application.put_env(:pinchflat, :yt_dlp_executable, System.find_executable("yt-dlp"))

    on_exit(fn ->
      Application.put_env(:pinchflat, :media_directory, previous_media)
      Application.put_env(:pinchflat, :extras_directory, previous_extras)
      Application.put_env(:pinchflat, :yt_dlp_executable, test_executable)
      File.rm_rf!(root)
    end)

    media_path = Path.join(root, "Archive episode.mkv")
    metadata_path = Path.join(root, "Archive episode.info.json")
    File.write!(media_path, "existing archived media")

    File.write!(
      metadata_path,
      Jason.encode!(%{id: @video_id, title: "Archive episode", upload_date: "20251208", channel_id: @channel_id})
    )

    profile =
      media_profile_fixture(%{
        download_metadata: true,
        output_path_template: "Archive/Season {{ upload_year }}/{{ title }}.{{ ext }}"
      })

    assert {:ok, source} =
             Sources.create_archived_channel(%{
               "custom_name" => "Archived channel",
               "collection_id" => @channel_id,
               "description" => "Local archive",
               "media_profile_id" => profile.id
             })

    assert source.collection_id == @channel_id
    assert source.owner_channel_id == @channel_id
    assert source.description == "Local archive"
    assert %DateTime{} = source.archived_at
    refute source.enabled
    refute source.download_media

    assert {:ok, %{entries: [%{status: :ready}]} = preview} = LocalImport.preview(source.id, "")
    assert {:ok, %{imported: 1}} = LocalImport.apply_preview(source.id, "", preview.fingerprint)

    item = Repo.get_by!(MediaItem, source_id: source.id, media_id: @video_id)
    assert item.uploaded_at == ~U[2025-12-08 00:00:00Z]
    assert item.media_filepath == media_path
    assert item.metadata_filepath == metadata_path
    assert item.prevent_culling
    assert File.read!(media_path) == "existing archived media"
    assert Repo.aggregate(Oban.Job, :count) == 0

    relocated = Path.join([root, "Archive", "Season 2025", "Archive episode.mkv"])
    relocated_sidecar = Path.rootname(relocated) <> ".info.json"

    stub(YtDlpRunnerMock, :run, fn url, :predict_filepath_from_metadata = action, opts, output, runner_opts ->
      assert :simulate in opts
      assert :skip_download in opts
      info_path = Keyword.fetch!(opts, :load_info_json)
      assert %{"id" => @video_id, "channel_id" => @channel_id} = Jason.decode!(File.read!(info_path))
      assert {:ok, _} = result = CommandRunner.run(url, action, opts, output, runner_opts)
      result
    end)

    {:ok, plan} = Reconciliation.create_plan(%{mode: :full, source_id: source.id, status: :building})
    assert :ok = perform_job(ReconcileWorker, %{"op" => "build", "plan_id" => plan.id})
    assert Repo.reload!(plan).status == :ready
    assert :ok = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})
    assert Repo.reload!(plan).status == :applied

    relocated_item = Repo.reload!(item)
    assert relocated_item.media_filepath == relocated
    assert relocated_item.metadata_filepath == relocated_sidecar
    assert File.read!(relocated) == "existing archived media"
    assert %{"id" => @video_id} = Jason.decode!(File.read!(relocated_sidecar))
    refute File.exists?(media_path)
    refute File.exists?(metadata_path)
  end

  test "an archived source rejects network actions and protects pre-existing media from automatic deletion" do
    profile = media_profile_fixture(%{retention_period_days: 1})

    {:ok, source} =
      Sources.create_archived_channel(%{
        custom_name: "Archive",
        collection_id: @channel_id,
        media_profile_id: profile.id
      })

    item =
      media_item_with_attachments(%{
        source_id: source.id,
        media_id: @video_id,
        media_downloaded_at: DateTime.add(DateTime.utc_now(:second), -30, :day),
        prevent_culling: false
      })

    assert {:error, changeset} = Sources.update_source(source, %{enabled: true, download_media: true})
    assert %{enabled: ["activate this archived channel first"]} = errors_on(changeset)
    assert {:error, :archived_source} = SourceActions.kickoff(:force_index, source)
    source_job = %Oban.Job{args: %{"id" => source.id, "force" => true}}
    assert {:cancel, :archived_source} = MediaCollectionIndexingWorker.perform(source_job)
    assert :ok = FastIndexingWorker.perform(source_job)
    assert {:cancel, :archived_source} = SourceMetadataStorageWorker.perform(source_job)

    assert {:cancel, :archived_source} =
             MediaDownloadWorker.perform(%Oban.Job{args: %{"id" => item.id, "force" => true}})

    assert :ok = MediaRetentionWorker.perform(%Oban.Job{})
    assert Repo.reload!(item).media_filepath == item.media_filepath
    assert File.regular?(item.media_filepath)
    assert {:error, :archived_source} = Pinchflat.Media.delete_media_files(item, %{}, reason: :retention)
  end

  test "an active channel can be archived and only the same YouTube channel can activate it" do
    profile = media_profile_fixture()

    source =
      Pinchflat.SourcesFixtures.source_fixture(%{
        media_profile_id: profile.id,
        collection_id: @channel_id,
        original_url: "https://www.youtube.com/channel/" <> @channel_id
      })

    item = media_item_with_attachments(%{source_id: source.id, media_id: @video_id})
    bytes = File.read!(item.media_filepath)

    assert {:ok, archive} = Sources.archive_channel(source)
    assert archive.archived_at
    refute archive.enabled
    refute archive.download_media

    wrong_id = "UC" <> String.duplicate("b", 22)

    expect(YtDlpRunnerMock, :run, fn _, :get_source_details, _, _, _ ->
      {:ok, Jason.encode!(%{channel_id: wrong_id, playlist_id: wrong_id})}
    end)

    assert {:error, :archived_channel_unavailable} = Sources.activate_archived_channel(archive)
    assert Sources.get_source!(archive.id).archived_at == archive.archived_at

    expect(YtDlpRunnerMock, :run, fn _, :get_source_details, _, _, _ ->
      {:ok, Jason.encode!(%{channel_id: @channel_id, playlist_id: @channel_id, channel: "Archive"})}
    end)

    assert {:ok, active} = Sources.activate_archived_channel(archive)
    assert active.enabled
    refute active.archived_at
    refute active.download_media
    assert Repo.reload!(item).media_filepath == item.media_filepath
    assert File.read!(item.media_filepath) == bytes
  end

  test "a full plan created before archiving cannot remove media or schedule a download" do
    source =
      Pinchflat.SourcesFixtures.source_fixture(%{
        collection_id: @channel_id,
        original_url: "https://www.youtube.com/channel/" <> @channel_id
      })

    item = media_item_with_attachments(%{source_id: source.id, media_id: @video_id})
    bytes = File.read!(item.media_filepath)
    {:ok, plan} = Reconciliation.create_plan(%{mode: :full, source_id: source.id, status: :ready})

    assert 2 =
             Reconciliation.create_plan_items([
               %{
                 reconcile_plan_id: plan.id,
                 media_item_id: item.id,
                 action: :delete,
                 attribute: "media",
                 from_path: item.media_filepath
               },
               %{
                 reconcile_plan_id: plan.id,
                 media_item_id: item.id,
                 action: :redownload,
                 attribute: "media",
                 from_path: nil
               }
             ])

    assert {:ok, archived} = Sources.archive_channel(source)
    assert archived.archived_at
    assert :ok = perform_job(ReconcileWorker, %{"op" => "apply", "plan_id" => plan.id})
    assert Repo.reload!(plan).status == :applied
    assert Repo.reload!(item).media_filepath == item.media_filepath
    assert File.read!(item.media_filepath) == bytes
    refute_enqueued(worker: MediaDownloadWorker)
  end

  test "requires a channel ID instead of a handle or a video ID" do
    attrs = %{custom_name: "Archive", collection_id: "@archived", media_profile_id: media_profile_fixture().id}
    assert {:error, changeset} = Sources.create_archived_channel(attrs)
    assert %{collection_id: ["must be a YouTube channel ID starting with UC"]} = errors_on(changeset)
  end
end
