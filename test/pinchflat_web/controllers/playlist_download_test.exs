defmodule PinchflatWeb.PlaylistDownloadTest do
  use PinchflatWeb.ConnCase

  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Repo
  alias Pinchflat.Settings

  test "a playlist download finishes with a playlist file beside the existing downloads", %{conn: conn} do
    Settings.set(onboarding: false)

    profile =
      media_profile_fixture(%{
        download_nfo: false,
        download_thumbnail: false,
        download_source_images: false,
        download_metadata: false
      })

    source =
      source_fixture(%{
        collection_type: :playlist,
        collection_name: "My mix",
        playlist_files: true,
        media_profile_id: profile.id,
        output_path_template_override: "/Playlist/{{ title }}.{{ ext }}"
      })

    dir = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "Playlist")
    File.mkdir_p!(dir)
    existing_path = Path.join(dir, "existing.mp4")
    File.write!(existing_path, "existing video")

    media_item_fixture(%{
      source_id: source.id,
      media_id: "existing",
      title: "Existing",
      playlist_index: 2,
      media_filepath: existing_path,
      media_downloaded_at: DateTime.utc_now()
    })

    item =
      media_item_fixture(%{source_id: source.id, media_id: "new", title: "New", playlist_index: 1, media_filepath: nil})

    destination = Path.join(dir, "new.mp4")
    stub(DiskSpaceCheckerMock, :available_bytes, fn _ -> {:ok, 1_000_000_000} end)
    stub(UserScriptRunnerMock, :run, fn _, _ -> {:ok, "", 0} end)
    stub(HTTPClientMock, :get, fn _, _, _ -> {:ok, ""} end)

    stub(YtDlpRunnerMock, :run, fn
      _, :get_downloadable_status, _, _, _ ->
        {:ok, "{}"}

      _, :download_thumbnail, _, _, _ ->
        {:ok, ""}

      _, :download, _, _, _ ->
        File.write!(destination, "new video")

        metadata =
          render_parsed_metadata(:media_metadata)
          |> Map.drop(["thumbnails", "infojson_filename", "requested_subtitles"])
          |> Map.merge(%{
            "id" => item.media_id,
            "original_url" => item.original_url,
            "filepath" => destination,
            "playlist_index" => 1
          })

        {:ok, Jason.encode!(metadata)}
    end)

    conn = post(conn, ~p"/sources/#{source}/media/#{item}/force_download")
    assert redirected_to(conn) == ~p"/sources/#{source}/media/#{item}"
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :media_fetching)
    downloaded = Repo.reload!(item)
    assert downloaded.media_filepath == destination
    assert %DateTime{} = downloaded.media_downloaded_at
    assert File.read!(destination) == "new video"
    assert File.read!(existing_path) == "existing video"
    contents = File.read!(Path.join(dir, "My mix.m3u"))
    assert contents =~ "#PINCHFLAT-NGX-SOURCE:#{source.id}"
    assert contents =~ "new.mp4"
    assert contents =~ "existing.mp4"
    assert :binary.match(contents, "new.mp4") < :binary.match(contents, "existing.mp4")
  end
end
