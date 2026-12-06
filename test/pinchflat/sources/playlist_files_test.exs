defmodule Pinchflat.Sources.PlaylistFilesTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Sources
  alias Pinchflat.Sources.PlaylistFiles
  alias Pinchflat.Sources.PlaylistMembership

  setup do
    dir = Path.join(System.tmp_dir!(), "playlist-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    source = source_fixture(%{collection_type: :channel, playlist_files: true})
    {:ok, dir: dir, source: source}
  end

  test "writes one playlist file per playlist in playlist order", %{dir: dir, source: source} do
    a = downloaded(source, dir, "Talks/a.mp4", %{media_id: "a", title: "Alpha", duration_seconds: 61})
    b = downloaded(source, dir, "b.mp4", %{media_id: "b", title: "Beta"})
    media_item_fixture(%{source_id: source.id, media_id: "pending", media_filepath: nil})

    membership(source, "a", "PL1", "Talks", 0, 1)
    membership(source, "b", "PL1", "Talks", 0, 0)
    membership(source, "pending", "PL1", "Talks", 0, 2)
    membership(source, "a", "PL2", "Best of", 1, 0)

    assert {:ok, 2} = PlaylistFiles.sync(source)

    assert File.read!(Path.join(dir, "Talks.m3u")) ==
             Enum.join(
               ["#EXTM3U", "#PLAYLIST:Talks", PlaylistFiles.marker(source), "#EXTINF:-1,Beta", "b.mp4"] ++
                 ["#EXTINF:61,Alpha", "Talks/a.mp4"],
               "\n"
             ) <> "\n"

    assert File.read!(Path.join(dir, "Best of.m3u")) =~ "Talks/a.mp4"
    assert a.media_filepath =~ dir and b.media_filepath =~ dir
  end

  test "keeps two playlists with the same title apart", %{dir: dir, source: source} do
    downloaded(source, dir, "x.mp4", %{media_id: "x"})
    membership(source, "x", "PLone", "Same", 0, 0)
    membership(source, "x", "PLtwo", "Same", 1, 0)

    assert {:ok, 2} = PlaylistFiles.sync(source)
    assert File.exists?(Path.join(dir, "Same (PLone).m3u"))
    assert File.exists?(Path.join(dir, "Same (PLtwo).m3u"))
  end

  test "writes to the channel folder even when only one episode has downloaded", %{source: source} do
    dir = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "Channel-#{source.id}")
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, source} =
      Sources.update_source(source, %{
        custom_name: Path.basename(dir),
        output_path_template_override:
          "/{{ source_custom_name }}/{{ upload_yyyy_mm_dd }} {{ title }}/{{ title }} [{{ id }}].{{ ext }}"
      })

    downloaded(source, dir, "2024-10-07 계를 NASA에서 만/Talks/계를 NASA에서 만 [example].mp4", %{media_id: "example"})
    membership(source, "example", "PL1", "Talks", 0, 0)

    assert {:ok, 1} = PlaylistFiles.sync(source)
    assert File.read!(Path.join(dir, "Talks.m3u")) =~ "2024-10-07 계를 NASA에서 만/Talks/계를 NASA에서 만 [example].mp4"
  end

  test "never replaces or removes playlist files it did not write", %{dir: dir, source: source} do
    downloaded(source, dir, "x.mp4", %{media_id: "x"})
    membership(source, "x", "PL1", "Mine", 0, 0)
    File.write!(Path.join(dir, "Mine.m3u"), "#EXTM3U\nhand-made.mp4\n")
    File.write!(Path.join(dir, "Other.m3u"), "#EXTM3U\nother.mp4\n")

    assert {:ok, 0} = PlaylistFiles.sync(source)
    assert File.read!(Path.join(dir, "Mine.m3u")) == "#EXTM3U\nhand-made.mp4\n"
    assert File.exists?(Path.join(dir, "Other.m3u"))
  end

  test "removes its files for playlists that are gone and when turned off", %{dir: dir, source: source} do
    downloaded(source, dir, "x.mp4", %{media_id: "x"})
    membership(source, "x", "PL1", "Old", 0, 0)
    assert {:ok, 1} = PlaylistFiles.sync(source)

    Repo.delete_all(PlaylistMembership)
    membership(source, "x", "PL2", "New", 0, 0)
    assert {:ok, 1} = PlaylistFiles.sync(source)
    refute File.exists?(Path.join(dir, "Old.m3u"))
    assert File.exists?(Path.join(dir, "New.m3u"))

    {:ok, source} = Sources.update_source(source, %{playlist_files: false})
    assert {:ok, 0} = PlaylistFiles.sync(source)
    refute File.exists?(Path.join(dir, "New.m3u"))
  end

  test "writes into the source's channel subfolder when Source Folder and {{ channel }} are both set", %{
    source: source
  } do
    source_folder_name = "SourceFolder-#{source.id}"
    source_folder = Path.join(Application.fetch_env!(:pinchflat, :media_directory), source_folder_name)
    channel_name = "Channel-#{source.id}"
    channel_dir = Path.join(source_folder, channel_name)
    on_exit(fn -> File.rm_rf!(source_folder) end)

    {:ok, source} =
      Sources.update_source(source, %{
        collection_name: channel_name,
        download_subdirectory: source_folder_name,
        output_path_template_override: "/{{ channel }}/{{ upload_yyyy_mm_dd }} - {{ title }}.{{ ext }}"
      })

    downloaded(source, channel_dir, "2026-01-01 - Alpha.mp4", %{media_id: "alpha", title: "Alpha"})
    membership(source, "alpha", "PL1", "Talks", 0, 0)

    assert {:ok, 1} = PlaylistFiles.sync(source)
    assert File.read!(Path.join(channel_dir, "Talks.m3u")) =~ "2026-01-01 - Alpha.mp4"
    refute File.exists?(Path.join(source_folder, "Talks.m3u"))
  end

  test "writes to SourceFolder/Channel with relative playlist subfolder entries when playlist_subfolders is on", %{
    source: source
  } do
    source_folder_name = "SourceFolder-#{source.id}"
    source_folder = Path.join(Application.fetch_env!(:pinchflat, :media_directory), source_folder_name)
    channel_name = "Channel-#{source.id}"
    channel_dir = Path.join(source_folder, channel_name)
    on_exit(fn -> File.rm_rf!(source_folder) end)

    {:ok, source} =
      Sources.update_source(source, %{
        collection_name: channel_name,
        download_subdirectory: source_folder_name,
        playlist_subfolders: true,
        output_path_template_override: "/{{ channel }}/{{ upload_yyyy_mm_dd }} - {{ title }}.{{ ext }}"
      })

    downloaded(source, channel_dir, "Talks/2026-01-01 - Alpha.mp4", %{media_id: "alpha", title: "Alpha"})
    membership(source, "alpha", "PL1", "Talks", 0, 0)

    assert {:ok, 1} = PlaylistFiles.sync(source)
    assert File.read!(Path.join(channel_dir, "Talks.m3u")) =~ "Talks/2026-01-01 - Alpha.mp4"
    refute File.exists?(Path.join(source_folder, "Talks.m3u"))
    refute File.exists?(Path.join([channel_dir, "Talks", "Talks.m3u"]))
  end

  test "keeps playlist files in the stable folder above per-video folders like {{ upload_year }}", %{source: source} do
    source_folder_name = "SourceFolder-#{source.id}"
    source_folder = Path.join(Application.fetch_env!(:pinchflat, :media_directory), source_folder_name)
    channel_name = "Channel-#{source.id}"
    channel_dir = Path.join(source_folder, channel_name)
    on_exit(fn -> File.rm_rf!(source_folder) end)

    {:ok, source} =
      Sources.update_source(source, %{
        collection_name: channel_name,
        download_subdirectory: source_folder_name,
        output_path_template_override: "/{{ channel }}/{{ upload_year }}/{{ title }}.{{ ext }}"
      })

    downloaded(source, channel_dir, "2026/Alpha.mp4", %{media_id: "alpha", title: "Alpha"})
    membership(source, "alpha", "PL1", "Talks", 0, 0)

    assert {:ok, 1} = PlaylistFiles.sync(source)
    assert File.read!(Path.join(channel_dir, "Talks.m3u")) =~ "2026/Alpha.mp4"
    refute File.exists?(Path.join([channel_dir, "2026", "Talks.m3u"]))
  end

  test "substitutes {{ channel_id }} and stays above per-video folders without Source Folder", %{source: source} do
    channel_id = "UC-#{source.id}"
    channel_dir = Path.join(Application.fetch_env!(:pinchflat, :media_directory), channel_id)
    on_exit(fn -> File.rm_rf!(channel_dir) end)

    {:ok, source} =
      Sources.update_source(source, %{
        collection_id: channel_id,
        output_path_template_override: "/{{ channel_id }}/{{ upload_year }}/{{ title }}.{{ ext }}"
      })

    downloaded(source, channel_dir, "2026/Alpha.mp4", %{media_id: "alpha", title: "Alpha"})
    membership(source, "alpha", "PL1", "Talks", 0, 0)

    assert {:ok, 1} = PlaylistFiles.sync(source)
    assert File.read!(Path.join(channel_dir, "Talks.m3u")) =~ "2026/Alpha.mp4"
    refute File.exists?(Path.join([channel_dir, "2026", "Talks.m3u"]))
  end

  defp downloaded(source, dir, relative, attrs) do
    path = Path.join(dir, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "")
    media_item_fixture(Map.merge(%{source_id: source.id, media_filepath: path}, attrs))
  end

  defp membership(source, media_id, playlist_id, title, position, entry_index) do
    Repo.insert!(%PlaylistMembership{
      source_id: source.id,
      media_id: media_id,
      playlist_id: playlist_id,
      playlist_title: title,
      position: position,
      entry_index: entry_index
    })
  end
end
