defmodule Pinchflat.Sources.PlaylistFilesTest do
  use Pinchflat.DataCase

  import Mox
  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Media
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

  @tag :tmp_dir
  test "replaces a leftover playlist file from a deleted source while leaving existing sources and hand-written files alone",
       %{tmp_dir: dir, source: source} do
    deleted_source = source_fixture(%{collection_type: :channel, playlist_files: true})
    existing_source = source_fixture(%{collection_type: :channel, playlist_files: true})
    {:ok, _} = Sources.delete_source(deleted_source)

    downloaded(source, dir, "a.mp4", %{media_id: "a", title: "Alpha"})
    membership(source, "a", "PL1", "Orphan", 0, 0)
    membership(source, "a", "PL2", "Taken", 1, 0)
    membership(source, "a", "PL3", "Handmade", 2, 0)

    orphan_path = Path.join(dir, "Orphan.m3u")
    taken_path = Path.join(dir, "Taken.m3u")
    handmade_path = Path.join(dir, "Handmade.m3u")
    File.write!(orphan_path, "#EXTM3U\n#PLAYLIST:Orphan\n#{PlaylistFiles.marker(deleted_source)}\nstale.mp4\n")
    File.write!(taken_path, "#EXTM3U\n#PLAYLIST:Taken\n#{PlaylistFiles.marker(existing_source)}\nother.mp4\n")
    File.write!(handmade_path, "#EXTM3U\nhand-made.mp4\n")

    assert {:ok, 1} = PlaylistFiles.sync(source)
    assert File.read!(orphan_path) =~ PlaylistFiles.marker(source)
    assert File.read!(orphan_path) =~ "a.mp4"
    assert File.read!(taken_path) =~ PlaylistFiles.marker(existing_source)
    assert File.read!(taken_path) =~ "other.mp4"
    assert File.read!(handmade_path) == "#EXTM3U\nhand-made.mp4\n"
  end

  @tag :tmp_dir
  test "deleting a source with delete_files removes its playlist files without touching others", %{
    tmp_dir: dir,
    source: source
  } do
    stub(UserScriptRunnerMock, :run, fn _event_type, _data -> {:ok, "", 0} end)

    other_source = source_fixture(%{collection_type: :channel, playlist_files: true})
    downloaded(source, dir, "a.mp4", %{media_id: "a", title: "Alpha"})
    downloaded(other_source, dir, "b.mp4", %{media_id: "b", title: "Beta"})
    membership(source, "a", "PL1", "Mine", 0, 0)
    membership(other_source, "b", "PL2", "Hers", 0, 0)

    assert {:ok, 1} = PlaylistFiles.sync(source)
    assert {:ok, 1} = PlaylistFiles.sync(other_source)
    handmade_path = Path.join(dir, "Handmade.m3u")
    File.write!(handmade_path, "#EXTM3U\nhand-made.mp4\n")

    assert {:ok, _} = Sources.delete_source(source, delete_files: true)

    refute File.exists?(Path.join(dir, "Mine.m3u"))
    assert File.exists?(Path.join(dir, "Hers.m3u"))
    assert File.read!(handmade_path) == "#EXTM3U\nhand-made.mp4\n"
  end

  @tag :tmp_dir
  test "deleting a source without delete_files keeps its playlist files", %{tmp_dir: dir, source: source} do
    downloaded(source, dir, "a.mp4", %{media_id: "a", title: "Alpha"})
    membership(source, "a", "PL1", "Kept", 0, 0)
    assert {:ok, 1} = PlaylistFiles.sync(source)

    assert {:ok, _} = Sources.delete_source(source, delete_files: false)

    assert File.exists?(Path.join(dir, "Kept.m3u"))
  end

  @tag :tmp_dir
  test "excluding a playlist removes its .m3u when saving the source", %{tmp_dir: dir, source: source} do
    downloaded(source, dir, "a.mp4", %{media_id: "a", title: "Alpha"})
    membership(source, "a", "PLkeep", "Keep", 0, 0)
    membership(source, "a", "PLdrop", "Drop", 1, 0)
    assert {:ok, 2} = PlaylistFiles.sync(source)

    assert {:ok, updated} = Sources.update_source(source, %{excluded_playlist_ids: ["PLdrop"]})
    assert File.exists?(Path.join(dir, "Keep.m3u"))
    refute File.exists?(Path.join(dir, "Drop.m3u"))

    assert {:ok, _} = Sources.update_source(updated, %{playlist_files: false})
    refute File.exists?(Path.join(dir, "Keep.m3u"))
  end

  @tag :tmp_dir
  test "include mode writes files only for the selected playlists", %{tmp_dir: dir, source: source} do
    downloaded(source, dir, "a.mp4", %{media_id: "a", title: "Alpha"})
    membership(source, "a", "PLkeep", "Keep", 0, 0)
    membership(source, "a", "PLother", "Other", 1, 0)
    assert {:ok, 2} = PlaylistFiles.sync(source)

    assert {:ok, updated} =
             Sources.update_source(source, %{playlist_filter_mode: :include, excluded_playlist_ids: ["PLkeep"]})

    assert File.exists?(Path.join(dir, "Keep.m3u"))
    refute File.exists?(Path.join(dir, "Other.m3u"))

    assert {:ok, _} = Sources.update_source(updated, %{playlist_filter_mode: :exclude})
    refute File.exists?(Path.join(dir, "Keep.m3u"))
    assert File.exists?(Path.join(dir, "Other.m3u"))
  end

  @tag :tmp_dir
  test "saving a source does not block on playlist file I/O errors", %{tmp_dir: dir, source: source} do
    downloaded(source, dir, "a.mp4", %{media_id: "a", title: "Alpha"})
    membership(source, "a", "PLlong", String.duplicate("a", 253), 0, 0)

    assert {:ok, updated} = Sources.update_source(source, %{custom_name: "Renamed"})
    assert updated.custom_name == "Renamed"
  end

  test "changing output settings syncs playlist files after commit", %{source: source} do
    channel_name = "Channel-#{source.id}"
    channel_dir = Path.join(Application.fetch_env!(:pinchflat, :media_directory), channel_name)
    on_exit(fn -> File.rm_rf!(channel_dir) end)

    {:ok, source} = Sources.update_source(source, %{collection_name: channel_name})
    downloaded(source, Path.join(channel_dir, "2026"), "Alpha.mp4", %{media_id: "alpha", title: "Alpha"})
    membership(source, "alpha", "PL1", "Talks", 0, 0)

    assert {:ok, _updated} =
             Sources.update_source(source, %{
               output_path_template_override: "/{{ channel }}/{{ upload_year }}/{{ title }}.{{ ext }}"
             })

    assert File.read!(Path.join(channel_dir, "Talks.m3u")) =~ "2026/Alpha.mp4"
  end

  @tag :tmp_dir
  test "removes stale playlist files from the last known directory when no downloaded files remain", %{
    tmp_dir: dir,
    source: source
  } do
    other_source = source_fixture(%{collection_type: :channel, playlist_files: true})
    item = downloaded(source, dir, "a.mp4", %{media_id: "a", title: "Alpha"})
    membership(source, "a", "PL1", "Mine", 0, 0)
    assert {:ok, 1} = PlaylistFiles.sync(source)

    handmade_path = Path.join(dir, "Handmade.m3u")
    other_path = Path.join(dir, "OtherSource.m3u")
    File.write!(handmade_path, "#EXTM3U\nhand-made.mp4\n")
    File.write!(other_path, "#EXTM3U\n#PLAYLIST:OtherSource\n#{PlaylistFiles.marker(other_source)}\nother.mp4\n")

    File.rm!(item.media_filepath)

    assert {:ok, 0} = PlaylistFiles.sync(source)
    refute File.exists?(Path.join(dir, "Mine.m3u"))
    assert File.read!(handmade_path) == "#EXTM3U\nhand-made.mp4\n"
    assert File.exists?(other_path)
  end

  test "removes stale playlist files from the source-level folder when all media records are gone", %{
    source: source
  } do
    stub(UserScriptRunnerMock, :run, fn _event_type, _data -> {:ok, "", 0} end)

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

    item = downloaded(source, channel_dir, "2026-01-01 - Alpha.mp4", %{media_id: "alpha", title: "Alpha"})
    membership(source, "alpha", "PL1", "Talks", 0, 0)
    assert {:ok, 1} = PlaylistFiles.sync(source)
    assert File.exists?(Path.join(channel_dir, "Talks.m3u"))

    handmade_path = Path.join(channel_dir, "Handmade.m3u")
    File.write!(handmade_path, "#EXTM3U\nhand-made.mp4\n")

    {:ok, _} = Media.delete_media_item(item, delete_files: true)

    assert {:ok, 0} = PlaylistFiles.sync(source)
    refute File.exists?(Path.join(channel_dir, "Talks.m3u"))
    assert File.read!(handmade_path) == "#EXTM3U\nhand-made.mp4\n"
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
