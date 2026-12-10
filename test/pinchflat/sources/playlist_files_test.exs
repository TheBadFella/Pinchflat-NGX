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

  describe "playlist sources" do
    test "enabling playlist files uses the content folder below the fixed output directory" do
      media_root = Application.fetch_env!(:pinchflat, :media_directory)
      dir = Path.join(media_root, "Playlist-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)

      playlist =
        source_fixture(%{
          collection_type: :playlist,
          collection_name: "Existing mix",
          custom_name: Path.relative_to(dir, media_root),
          output_path_template_override: "/{{ source_custom_name }}/Season {{ upload_year }}/{{ title }}.{{ ext }}",
          playlist_files: false
        })

      downloaded(playlist, dir, "Season 2026/one.mp4", %{media_id: "one", playlist_index: 1})
      downloaded(playlist, dir, "Season 2026/two.mp4", %{media_id: "two", playlist_index: 2})
      old_path = Path.join(dir, "Existing mix.m3u")
      File.write!(old_path, "#EXTM3U\n#{PlaylistFiles.marker(playlist)}\nSeason 2026/one.mp4\n")

      assert {:ok, playlist} = Sources.update_source(playlist, %{playlist_files: true})
      season_path = Path.join(dir, "Season 2026/Existing mix.m3u")
      assert File.read!(season_path) =~ "\none.mp4\n"
      refute File.exists?(old_path)

      downloaded(playlist, dir, "Season 2025/three.mp4", %{media_id: "three", playlist_index: 3})
      assert {:ok, 1} = PlaylistFiles.sync(playlist)
      assert File.read!(old_path) =~ "\nSeason 2025/three.mp4\n"
      refute File.exists?(season_path)
    end

    test "writes one file named after collection_name in index, uploaded_at, id order", %{dir: dir} do
      playlist =
        source_fixture(%{
          collection_type: :playlist,
          collection_name: "Watch: Later / 2026",
          playlist_files: true
        })

      other_source = source_fixture(%{collection_type: :channel})
      downloaded(other_source, dir, "other.mp4", %{media_id: "other", title: "Other", playlist_index: 0})

      downloaded(playlist, dir, "sub/b.mp4", %{
        media_id: "b",
        title: "Second",
        duration_seconds: 90,
        playlist_index: 2,
        uploaded_at: ~U[2026-01-02 00:00:00Z]
      })

      downloaded(playlist, dir, "a.mp4", %{
        media_id: "a",
        title: "First",
        duration_seconds: 45,
        playlist_index: 1,
        uploaded_at: ~U[2026-01-03 00:00:00Z]
      })

      downloaded(playlist, dir, "c.mp4", %{
        media_id: "c",
        title: "Tie Earlier",
        playlist_index: 2,
        uploaded_at: ~U[2026-01-01 00:00:00Z]
      })

      media_item_fixture(%{source_id: playlist.id, media_id: "pending", media_filepath: nil, playlist_index: 0})

      assert {:ok, 1} = PlaylistFiles.sync(playlist)

      m3u_path = Path.join(dir, "Watch_ Later _ 2026.m3u")

      assert File.read!(m3u_path) ==
               Enum.join(
                 [
                   "#EXTM3U",
                   "#PLAYLIST:Watch: Later / 2026",
                   PlaylistFiles.marker(playlist),
                   "#EXTINF:45,First",
                   "a.mp4",
                   "#EXTINF:-1,Tie Earlier",
                   "c.mp4",
                   "#EXTINF:90,Second",
                   "sub/b.mp4"
                 ],
                 "\n"
               ) <> "\n"
    end

    test "updates on item deletion and removes its file when turned off", %{dir: dir} do
      playlist =
        source_fixture(%{
          collection_type: :playlist,
          collection_name: "My Mix",
          playlist_files: true
        })

      first = downloaded(playlist, dir, "one.mp4", %{media_id: "one", title: "One", playlist_index: 1})
      _second = downloaded(playlist, dir, "two.mp4", %{media_id: "two", title: "Two", playlist_index: 2})

      assert {:ok, 1} = PlaylistFiles.sync(playlist)
      m3u_path = Path.join(dir, "My Mix.m3u")
      assert File.read!(m3u_path) =~ "one.mp4"
      assert File.read!(m3u_path) =~ "two.mp4"

      expect(UserScriptRunnerMock, :run, fn :media_deleted, _ -> {:ok, "", 0} end)
      {:ok, _} = Media.delete_media_files(first)
      refute File.read!(m3u_path) =~ "one.mp4"
      assert File.read!(m3u_path) =~ "two.mp4"

      {:ok, _playlist} = Sources.update_source(playlist, %{playlist_files: false})
      refute File.exists?(m3u_path)
    end

    test "removes its file in a fixed folder when the last downloaded item is deleted" do
      playlist =
        source_fixture(%{
          collection_type: :playlist,
          collection_name: "Fixed Mix",
          playlist_files: true
        })

      dir = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "Playlist-#{playlist.id}")
      on_exit(fn -> File.rm_rf!(dir) end)

      {:ok, playlist} =
        Sources.update_source(playlist, %{
          custom_name: Path.basename(dir),
          output_path_template_override: "/{{ source_custom_name }}/{{ title }} [{{ id }}].{{ ext }}"
        })

      only = downloaded(playlist, dir, "only.mp4", %{media_id: "only", title: "Only", playlist_index: 1})
      assert {:ok, 1} = PlaylistFiles.sync(playlist)
      m3u_path = Path.join(dir, "Fixed Mix.m3u")
      assert File.exists?(m3u_path)

      expect(UserScriptRunnerMock, :run, fn :media_deleted, _ -> {:ok, "", 0} end)
      {:ok, _} = Media.delete_media_item(only, delete_files: true)
      refute File.exists?(m3u_path)
    end

    test "does not substitute the playlist title for a video's channel folder", %{dir: dir} do
      playlist =
        source_fixture(%{
          collection_type: :playlist,
          collection_name: "Mix",
          playlist_files: true,
          output_path_template_override: "/{{ channel }}/Season {{ upload_year }}/{{ title }}.{{ ext }}"
        })

      only = downloaded(playlist, dir, "Uploader/Season 2026/one.mp4", %{media_id: "one", playlist_index: 1})
      expected_directory = Path.join(dir, "Uploader/Season 2026")
      assert PlaylistFiles.directory_for(playlist) == expected_directory
      assert {:ok, 1} = PlaylistFiles.sync(playlist)
      m3u = Path.join(expected_directory, "Mix.m3u")
      assert File.read!(m3u) =~ "one.mp4"
      expect(UserScriptRunnerMock, :run, fn :media_deleted, _ -> {:ok, "", 0} end)
      assert {:ok, _} = Media.delete_media_item(only, delete_files: true)
      refute File.exists?(m3u)
    end

    test "enabling the option writes existing downloads and deleting the source cleans up", %{dir: dir} do
      playlist = source_fixture(%{collection_type: :playlist, collection_name: "Existing mix", playlist_files: false})
      downloaded(playlist, dir, "existing.mp4", %{media_id: "existing", playlist_index: 1})
      m3u = Path.join(dir, "Existing mix.m3u")
      refute File.exists?(m3u)
      assert {:ok, playlist} = Sources.update_source(playlist, %{playlist_files: true})
      assert File.read!(m3u) =~ "existing.mp4"
      stub(UserScriptRunnerMock, :run, fn :media_deleted, _ -> {:ok, "", 0} end)
      assert {:ok, _} = Sources.delete_source(playlist, delete_files: true)
      refute File.exists?(m3u)
    end

    test "never replaces or removes a user's own .m3u file", %{dir: dir} do
      playlist =
        source_fixture(%{
          collection_type: :playlist,
          collection_name: "Mine",
          playlist_files: true
        })

      downloaded(playlist, dir, "x.mp4", %{media_id: "x", playlist_index: 1})
      File.write!(Path.join(dir, "Mine.m3u"), "#EXTM3U\nhand-made.mp4\n")
      File.write!(Path.join(dir, "Other.m3u"), "#EXTM3U\nother.mp4\n")

      assert {:ok, 0} = PlaylistFiles.sync(playlist)
      assert File.read!(Path.join(dir, "Mine.m3u")) == "#EXTM3U\nhand-made.mp4\n"
      assert File.exists?(Path.join(dir, "Other.m3u"))
    end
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
