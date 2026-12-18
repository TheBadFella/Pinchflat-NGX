defmodule Pinchflat.SponsorBlock.RefreshDispatcherWorkerTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.SponsorBlock.RefreshDispatcherWorker
  alias Pinchflat.SponsorBlock.RefreshWorker

  @interval_key :sponsorblock_refresh_interval_days

  setup do
    previous = Application.fetch_env(:pinchflat, @interval_key)
    Application.put_env(:pinchflat, @interval_key, 7)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:pinchflat, @interval_key, value)
        :error -> Application.delete_env(:pinchflat, @interval_key)
      end
    end)

    profile = media_profile_fixture(%{sponsorblock_mark_categories: ["sponsor"]})
    source = source_fixture(%{media_profile_id: profile.id})
    %{source: source, profile: profile}
  end

  test "selects downloaded YouTube Mark-only items with no recent attempt", %{source: source, profile: profile} do
    due = downloaded_item(source)
    stale = downloaded_item(source, %{sponsorblock_checked_at: days_ago(8), media_filepath: "/downloads/item.MKV"})
    webm = downloaded_item(source, %{media_filepath: "/downloads/item.webm"})
    recent = downloaded_item(source, %{sponsorblock_checked_at: days_ago(6)})
    unsupported = downloaded_item(source, %{media_filepath: "/downloads/audio.m4a"})
    protected = downloaded_item(source, %{prevent_download: true})
    pending = downloaded_item(source, %{media_downloaded_at: nil})
    disabled = disabled_source_item(profile, %{enabled: false})

    removed_source =
      %{media_profile_id: profile.id}
      |> source_fixture()
      |> change(removed_at: days_ago(2))
      |> Repo.update!()

    removed = downloaded_item(removed_source)
    other_site = disabled_source_item(profile, %{collection_id: "yt-dlp:other"})
    marks_off = disabled_source_item(profile, %{sponsorblock_mark_categories: []})
    remove = disabled_source_item(profile, %{sponsorblock_remove_categories: ["intro"]})
    watch_source = source_fixture(%{media_profile_id: profile.id, watch_window_days: 30})
    watched = media_item_with_attachments(%{source_id: watch_source.id, duration_seconds: 30, media_downloaded_at: nil})

    assert {:ok, %Pinchflat.MediaWatch.MediaWatch{}} =
             Pinchflat.MediaWatch.enroll_on_first_completion(watched, Repo.preload(watch_source, :media_profile))

    {:ok, watched} = Pinchflat.Media.update_media_item(watched, %{media_downloaded_at: days_ago(1)})

    assert :ok = RefreshDispatcherWorker.perform(%Oban.Job{})
    assert_enqueued(worker: RefreshWorker, args: %{id: due.id, scheduled: true})
    assert_enqueued(worker: RefreshWorker, args: %{id: stale.id, scheduled: true})
    assert_enqueued(worker: RefreshWorker, args: %{id: webm.id, scheduled: true})

    for item <- [recent, unsupported, protected, pending, disabled, removed, other_site, marks_off, remove, watched] do
      refute_enqueued(worker: RefreshWorker, args: %{id: item.id})
    end

    assert :ok = RefreshDispatcherWorker.perform(%Oban.Job{})
    assert length(all_enqueued(worker: RefreshWorker)) == 3
    assert {:error, :duplicate_job} = RefreshWorker.kickoff(due)
  end

  test "limits the batch and prefers files that have never been checked", %{source: source} do
    previously_checked = downloaded_item(source, %{sponsorblock_checked_at: days_ago(30)})
    first = Enum.map(1..10, fn _ -> downloaded_item(source) end)
    deferred = downloaded_item(source)

    assert :ok = RefreshDispatcherWorker.perform(%Oban.Job{})
    assert length(all_enqueued(worker: RefreshWorker)) == 10
    Enum.each(first, &assert_enqueued(worker: RefreshWorker, args: %{id: &1.id}))
    refute_enqueued(worker: RefreshWorker, args: %{id: previously_checked.id})
    refute_enqueued(worker: RefreshWorker, args: %{id: deferred.id})
  end

  test "cancels queued automatic jobs after disabling the schedule and keeps manual refresh available", %{
    source: source
  } do
    item = downloaded_item(source)
    assert :ok = RefreshDispatcherWorker.perform(%Oban.Job{})
    assert_enqueued(worker: RefreshWorker, args: %{id: item.id, scheduled: true})

    Application.put_env(:pinchflat, @interval_key, 0)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :media_fetching)
    assert is_nil(Repo.reload!(item).sponsorblock_checked_at)

    assert :ok = RefreshDispatcherWorker.perform(%Oban.Job{})
    refute_enqueued(worker: RefreshWorker)
    assert {:ok, _task} = RefreshWorker.kickoff(item)
    assert_enqueued(worker: RefreshWorker, args: %{id: item.id})
  end

  test "a queued refresh leaves the file and its size alone when another acquisition shares it", %{source: source} do
    path = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "shared-#{Ecto.UUID.generate()}.mp4")
    File.write!(path, "shared video bytes")
    on_exit(fn -> File.rm(path) end)
    item = downloaded_item(source, %{media_filepath: path})
    other = media_item_fixture(%{media_filepath: path})

    assert {:ok, _task} = RefreshWorker.kickoff(item)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :media_fetching)

    assert %DateTime{} = Repo.reload!(item).sponsorblock_checked_at
    assert Repo.reload!(other).media_filepath == path
    assert Repo.reload!(item).media_size_bytes == item.media_size_bytes
    assert File.read!(path) == "shared video bytes"
  end

  defp disabled_source_item(profile, attrs) do
    %{media_profile_id: profile.id} |> Map.merge(attrs) |> source_fixture() |> downloaded_item()
  end

  defp downloaded_item(source, attrs \\ %{}) do
    %{
      source_id: source.id,
      duration_seconds: 30,
      media_downloaded_at: days_ago(20),
      media_filepath: "/downloads/item.mp4"
    }
    |> Map.merge(attrs)
    |> media_item_fixture()
  end

  defp days_ago(days), do: DateTime.utc_now(:second) |> DateTime.add(-days, :day)
end
