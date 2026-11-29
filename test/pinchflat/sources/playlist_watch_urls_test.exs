defmodule Pinchflat.Sources.PlaylistWatchUrlsTest do
  use Pinchflat.DataCase

  import Mox
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Sources
  alias Pinchflat.Sources.Source

  setup :verify_on_exit!

  @playlist_id "PLRWvNQVqAeWIH8s4IZfWLylrMoIO379df"
  @playlist_url "https://www.youtube.com/playlist?list=#{@playlist_id}"
  @watch_url "https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=#{@playlist_id}&index=3"

  test "an Automatic source from a video opened in a playlist is saved as the playlist" do
    expect(YtDlpRunnerMock, :run, fn @playlist_url, :get_source_details, opts, _template, _runner_opts ->
      refute :no_playlist in opts
      {:ok, source_details_return_fixture(%{playlist_id: @playlist_id, playlist_title: "Woodworking"})}
    end)

    assert {:ok, source} =
             Sources.create_source(%{
               original_url: @watch_url,
               media_profile_id: media_profile_fixture().id,
               source_type: :automatic,
               download_media: false
             })

    assert source.original_url == @playlist_url
    assert source.collection_type == :playlist
    assert source.collection_id == @playlist_id
  end

  test "prefill detects a playlist before it sets the source type" do
    expect(YtDlpRunnerMock, :run, fn @playlist_url, :get_source_details, opts, _template, _runner_opts ->
      refute :no_playlist in opts
      {:ok, source_details_return_fixture(%{playlist_id: @playlist_id, playlist_title: "Woodworking"})}
    end)

    assert %{"source_type" => :playlist, "custom_name" => "Channel Name | Woodworking"} =
             Sources.enrich_new_source_attrs_from_url(%{"original_url" => @watch_url})
  end

  test "a Playlist source accepts the same URL" do
    changeset = Source.changeset(%Source{}, %{original_url: @watch_url, source_type: :playlist}, :initial)
    assert Ecto.Changeset.get_change(changeset, :original_url) == @playlist_url
  end

  test "keeps the video for Video sources, mixes, plain videos and saved sources" do
    for {url, type} <- [
          {@watch_url, :video},
          {"https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=RDdQw4w9WgXcQ", :automatic},
          {"https://www.youtube.com/watch?v=dQw4w9WgXcQ", :automatic},
          {"https://youtu.be/dQw4w9WgXcQ?list=bad%20id", :automatic}
        ] do
      changeset = Source.changeset(%Source{}, %{original_url: url, source_type: type}, :initial)
      assert Ecto.Changeset.get_change(changeset, :original_url) == url, url
    end

    changeset = Sources.change_source(source_fixture(), %{original_url: @watch_url})
    assert Ecto.Changeset.get_change(changeset, :original_url) == @watch_url
  end

  test "reads the playlist ID from short and mobile links" do
    assert Source.playlist_id_in_video_url("https://youtu.be/dQw4w9WgXcQ?list=#{@playlist_id}") == @playlist_id

    assert Source.playlist_id_in_video_url("https://m.youtube.com/watch?v=dQw4w9WgXcQ&list=#{@playlist_id}") ==
             @playlist_id

    refute Source.playlist_id_in_video_url(@playlist_url)

    curated = "RDCLAK5uy_kmPRjHDECIcuVwnKsx2Ng7fyNgFKWNJFs"
    assert Source.playlist_id_in_video_url("https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=#{curated}") == curated
  end
end
