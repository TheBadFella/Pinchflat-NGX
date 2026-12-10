defmodule PinchflatWeb.SponsorBlockRefreshTest do
  use PinchflatWeb.ConnCase

  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Repo
  alias Pinchflat.SponsorBlock.RefreshDispatcherWorker
  alias Pinchflat.SponsorBlock.RefreshWorker
  alias Pinchflat.SponsorBlock.Remux

  @id "CcTxty0yc6Q"

  test "refreshes the local chapter timeline through the media action and job", %{conn: conn} do
    profile = media_profile_fixture(%{sponsorblock_mark_categories: ["sponsor"]})
    source = source_fixture(%{media_profile_id: profile.id})
    item = media_item_with_attachments(%{source_id: source.id, media_id: @id, duration_seconds: 3})
    write_video(item.media_filepath)
    original = File.read!(item.media_filepath)
    original_thumbnail = File.read!(item.thumbnail_filepath)
    route = ~p"/sources/#{source.id}/media/#{item}"
    action = ~p"/sources/#{source.id}/media/#{item}/refresh_sponsorblock"

    assert conn |> get(route) |> html_response(200) =~ "Refresh SponsorBlock chapters"

    expect(HTTPClientMock, :get_with_response, 2, fn _, [], _ ->
      {:ok,
       %{
         status: 200,
         body:
           Jason.encode!([
             %{"segment" => [1, 2], "category" => "sponsor", "actionType" => "skip", "videoDuration" => 3}
           ])
       }}
    end)

    assert conn |> recycle() |> post(action) |> redirected_to() == route
    assert_enqueued(worker: RefreshWorker, args: %{id: item.id})
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :media_fetching)

    changed = File.read!(item.media_filepath)
    stamp = Pinchflat.MediaWatch.ReplacementIntent.file_stamp(item.media_filepath)
    assert changed != original
    assert Repo.reload!(item).media_size_bytes == byte_size(changed)
    assert File.read!(item.thumbnail_filepath) == original_thumbnail
    assert {:ok, %{native_chapters: [], chapters: chapters}} = Remux.inspect_media(item.media_filepath)
    assert {1000, 2000, "[SponsorBlock]: Sponsor"} in chapters

    assert conn |> recycle() |> post(action) |> redirected_to() == route
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :media_fetching)
    assert File.read!(item.media_filepath) == changed
    assert Pinchflat.MediaWatch.ReplacementIntent.file_stamp(item.media_filepath) == stamp
  end

  test "reads a matching info sidecar to restore native chapters from an older marked download", %{conn: conn} do
    profile = media_profile_fixture(%{sponsorblock_mark_categories: ["sponsor"]})
    source = source_fixture(%{media_profile_id: profile.id})
    item = media_item_with_attachments(%{source_id: source.id, media_id: @id, duration_seconds: 3})
    write_video(item.media_filepath)
    legacy = [{0, 1000, "Introduction"}, {1000, 2000, "[SponsorBlock]: Sponsor"}, {2000, 3000, "Main"}]
    {:ok, staged} = Remux.stage(item.media_filepath, legacy)
    File.rename!(staged, item.media_filepath)

    info_path = Path.rootname(item.media_filepath) <> ".info.json"
    native = [{0, 1500, "Introduction"}, {1500, 3000, "Main"}]

    chapters =
      Enum.map(native, fn {first, last, title} ->
        %{"start_time" => first / 1000, "end_time" => last / 1000, "title" => title}
      end)

    File.write!(info_path, Jason.encode!(%{"id" => @id, "duration" => 3, "chapters" => chapters}))
    {:ok, item} = Pinchflat.Media.update_media_item(item, %{metadata_filepath: info_path})

    expect(HTTPClientMock, :get_with_response, fn _, [], _ -> {:ok, %{status: 404}} end)
    post(conn, ~p"/sources/#{source.id}/media/#{item}/refresh_sponsorblock")
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :media_fetching)
    assert {:ok, %{native_chapters: ^native, chapters: ^native}} = Remux.inspect_media(item.media_filepath)
  end

  test "dispatches a refresh on existing media and waits until the next interval" do
    key = :sponsorblock_refresh_interval_days
    previous = Application.fetch_env!(:pinchflat, key)
    Application.put_env(:pinchflat, key, 7)
    on_exit(fn -> Application.put_env(:pinchflat, key, previous) end)

    profile = media_profile_fixture(%{sponsorblock_mark_categories: ["sponsor"]})
    source = source_fixture(%{media_profile_id: profile.id})

    item =
      media_item_with_attachments(%{
        source_id: source.id,
        media_id: @id,
        media_downloaded_at: DateTime.add(DateTime.utc_now(:second), -30, :day),
        duration_seconds: 3
      })

    write_video(item.media_filepath)

    expect(HTTPClientMock, :get_with_response, fn _, [], _ ->
      body =
        Jason.encode!([%{"segment" => [1, 2], "category" => "sponsor", "actionType" => "skip", "videoDuration" => 3}])

      {:ok, %{status: 200, body: body}}
    end)

    assert is_nil(item.sponsorblock_checked_at)
    assert :ok = RefreshDispatcherWorker.perform(%Oban.Job{})
    assert_enqueued(worker: RefreshWorker, args: %{id: item.id, scheduled: true})
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :media_fetching)
    assert {:ok, %{chapters: chapters}} = Remux.inspect_media(item.media_filepath)
    assert {1000, 2000, "[SponsorBlock]: Sponsor"} in chapters
    assert %DateTime{} = Repo.reload!(item).sponsorblock_checked_at

    assert :ok = RefreshDispatcherWorker.perform(%Oban.Job{})
    refute_enqueued(worker: RefreshWorker, args: %{id: item.id})
  end

  defp write_video(path) do
    assert {_, 0} =
             System.cmd("ffmpeg", [
               "-v",
               "error",
               "-y",
               "-f",
               "lavfi",
               "-i",
               "testsrc2=duration=3:size=160x90:rate=10",
               "-f",
               "lavfi",
               "-i",
               "sine=frequency=1000:duration=3",
               "-c:v",
               "libx264",
               "-c:a",
               "aac",
               path
             ])
  end
end
