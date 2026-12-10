defmodule Pinchflat.Library.MigrationPreviewTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures
  import Pinchflat.TasksFixtures

  alias Pinchflat.DeletionHistory.DeletionEvent
  alias Pinchflat.Library.MigrationPreview
  alias Pinchflat.Library.Youtube
  alias Pinchflat.Media
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.MediaWatch
  alias Pinchflat.Reconciliation
  alias Pinchflat.Sources
  alias Pinchflat.Sources.PlaylistMembership
  alias Pinchflat.SlowIndexing.MediaCollectionIndexingWorker

  @video_id "QDaiASMR001"
  @channel_id "UC" <> String.duplicate("a", 22)

  test "indexing a subscribed channel duplicates a previously downloaded individual video" do
    single =
      source_fixture(%{
        collection_type: :video,
        collection_id: @video_id,
        original_url: "https://www.youtube.com/watch?v=" <> @video_id
      })

    downloaded =
      media_item_with_attachments(%{
        source_id: single.id,
        media_id: @video_id,
        channel_id: @channel_id,
        media_downloaded_at: ~U[2026-11-25 12:00:00Z]
      })

    channel =
      source_fixture(%{
        collection_id: @channel_id,
        original_url: "https://www.youtube.com/channel/" <> @channel_id <> "/videos",
        download_media: false,
        index_frequency_minutes: 0
      })

    expect(YtDlpRunnerMock, :run, fn _, :get_media_attributes_for_collection, _, _, _ ->
      {:ok,
       Jason.encode!(%{
         id: @video_id,
         title: "Previously downloaded video",
         channel_id: @channel_id,
         live_status: "not_live",
         original_url: single.original_url,
         upload_date: "20261124"
       })}
    end)

    assert %{id: library_id, acquisition_ids: [first_id]} = Youtube.video(@video_id)
    assert first_id == downloaded.id

    perform_job(MediaCollectionIndexingWorker, %{id: channel.id, force: true})
    duplicate = Repo.get_by!(MediaItem, source_id: channel.id, media_id: @video_id)

    assert duplicate.id != downloaded.id
    assert duplicate.channel_id == downloaded.channel_id
    assert is_nil(duplicate.media_filepath)
    assert Repo.reload!(downloaded).media_filepath == downloaded.media_filepath
    assert File.regular?(downloaded.media_filepath)

    assert %{groups: [group], next_after_video_id: nil} = MigrationPreview.report()
    assert group.video_id == @video_id
    assert group.identity == :candidate
    assert group.channel_ids == [@channel_id]
    assert Enum.map(group.records, & &1.id) == [downloaded.id, duplicate.id]
    assert group.recorded_media_paths == [downloaded.media_filepath]

    assert %{id: ^library_id, acquisition_ids: [^first_id, second_id]} = Youtube.video(@video_id)
    assert second_id == duplicate.id

    assert {:ok, _} = Sources.delete_source(channel)
    assert %{id: ^library_id, acquisition_ids: [^first_id]} = Youtube.video(@video_id)
    assert File.regular?(downloaded.media_filepath)

    assert {:ok, _} = Sources.delete_source(single)
    assert %{id: ^library_id, acquisition_ids: []} = Youtube.video(@video_id)
    assert File.regular?(downloaded.media_filepath)
  end

  test "reports separate file ownership, profiles, watch and references without changing them" do
    single_profile = media_profile_fixture(%{retention_period_days: 30})
    playlist_profile = media_profile_fixture(%{preferred_resolution: :"720p", retention_period_days: 7})

    single =
      source_fixture(%{
        collection_type: :video,
        collection_id: @video_id,
        owner_channel_id: @channel_id,
        media_profile_id: single_profile.id,
        watch_window_days: 30
      })

    playlist =
      source_fixture(%{
        collection_type: :playlist,
        collection_id: "PLwithDifferentOwner",
        owner_channel_id: "UC" <> String.duplicate("b", 22),
        media_profile_id: playlist_profile.id
      })

    first = media_item_with_attachments(%{source_id: single.id, media_id: @video_id})
    {:ok, watch} = MediaWatch.enroll_on_first_completion(first, Repo.preload(single, :media_profile))
    {:ok, first} = Media.update_media_item(first, %{media_downloaded_at: DateTime.utc_now(:second)})
    second = media_item_with_metadata_attachments(%{source_id: playlist.id, media_id: @video_id, playlist_index: 27})

    Repo.insert!(%PlaylistMembership{
      source_id: playlist.id,
      media_id: @video_id,
      playlist_id: "PLwithDifferentOwner",
      playlist_title: "Imported playlist",
      position: 3,
      entry_index: 27
    })

    task_fixture(%{media_item_id: first.id})
    {:ok, plan} = Reconciliation.create_plan(%{mode: :local})

    Reconciliation.create_plan_items([
      %{reconcile_plan_id: plan.id, media_item_id: second.id, action: :skip, attribute: "media"}
    ])

    Repo.insert!(%DeletionEvent{kind: :media_files, reason: :user, media_item_id: second.id, media_id: @video_id})

    file_digests = Map.new([first, second], &{&1.media_filepath, digest(&1.media_filepath)})

    assert %{groups: [group], next_after_video_id: nil} = MigrationPreview.report()

    assert %{identity: :candidate, distinct_media_paths: 2, retention_differs: true, download_format_differs: true} =
             group

    assert group.channel_ids == [@channel_id]
    assert [first_record, second_record] = group.records
    assert first_record.uuid == first.uuid
    assert [%{id: watch_id, media_item_uuid: first_uuid}] = first_record.watch_records
    assert watch_id == watch.id
    assert first_uuid == first.uuid
    assert first_record.task_count == 1
    assert is_nil(second_record.channel_id)
    assert second_record.stored_metadata.metadata_filepath
    assert second_record.reconciliation_row_count == 1
    assert second_record.deletion_event_count == 1
    assert [%{entry_index: 27, position: 3}] = second_record.memberships
    assert group == hd(MigrationPreview.report().groups)
    assert Repo.reload!(first) == first
    assert Repo.reload!(second).media_filepath == second.media_filepath
    assert Repo.reload!(watch) == watch
    assert Map.new(file_digests, fn {path, _} -> {path, digest(path)} end) == file_digests
  end

  test "paginates stably and keeps unrelated providers and disputed channel IDs distinct" do
    youtube = source_fixture()
    another = source_fixture()
    other_site = source_fixture(%{collection_id: "yt-dlp:fixture"})
    conflicting_id = "UC" <> String.duplicate("b", 22)
    first_id = "AAAAAAAAAAA"
    second_id = "BBBBBBBBBBB"
    mixed_id = "CCCCCCCCCCC"

    media_item_fixture(%{source_id: youtube.id, media_id: first_id, channel_id: @channel_id})
    media_item_fixture(%{source_id: another.id, media_id: first_id, channel_id: conflicting_id})
    media_item_fixture(%{source_id: youtube.id, media_id: second_id})
    media_item_fixture(%{source_id: another.id, media_id: second_id})
    media_item_fixture(%{source_id: youtube.id, media_id: mixed_id})
    media_item_fixture(%{source_id: other_site.id, media_id: mixed_id})

    assert Youtube.uploader_id(%MediaItem{media_id: first_id, source: youtube}) == nil
    assert Youtube.uploader_id(%MediaItem{media_id: second_id, source: youtube}) == nil
    assert %{acquisition_ids: [_]} = Youtube.video(mixed_id)

    assert %{groups: [%{video_id: ^first_id, identity: :conflicting_channels}], next_after_video_id: ^first_id} =
             MigrationPreview.report("", 1)

    assert %{groups: [%{video_id: ^second_id, identity: :channel_unverified}], next_after_video_id: nil} =
             MigrationPreview.report(first_id, 1)
  end

  defp digest(path), do: :crypto.hash(:sha256, File.read!(path))
end
