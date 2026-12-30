defmodule Pinchflat.MediaWatch.OriginalArchiveTest do
  use Pinchflat.DataCase

  alias Pinchflat.Media.MediaItem
  alias Pinchflat.MediaWatch.MediaWatch, as: Watch
  alias Pinchflat.MediaWatch.OriginalArchive

  @moduletag :tmp_dir

  setup %{tmp_dir: media_root} do
    previous_root = Application.fetch_env!(:pinchflat, :media_directory)
    Application.put_env(:pinchflat, :media_directory, media_root)
    on_exit(fn -> Application.put_env(:pinchflat, :media_directory, previous_root) end)

    directory = Path.join(media_root, "archive")
    File.mkdir_p!(directory)
    %{watch: %Watch{id: System.unique_integer([:positive])}, directory: directory}
  end

  test "publishes the main file and present sidecars with a verifiable manifest", %{watch: watch, directory: directory} do
    main = write!(Path.join(directory, "talk.mkv"), "original media bytes")
    thumbnail = write!(Path.join(directory, "talk.jpg"), "thumbnail bytes")
    subtitle = write!(Path.join(directory, "talk.en.vtt"), "subtitle bytes")
    nfo = write!(Path.join(directory, "talk.nfo"), "<movie/>")

    item =
      media_item(%{
        media_filepath: main,
        thumbnail_filepath: thumbnail,
        subtitle_filepaths: [["en", subtitle]],
        nfo_filepath: nfo
      })

    assert {:ok, %{manifest_path: manifest_path, manifest: manifest}} =
             OriginalArchive.publish(watch, item)

    assert manifest_path == OriginalArchive.relative_manifest_path(watch.id)
    assert Enum.map(manifest["files"], & &1["role"]) == ["media", "thumbnail", "nfo", "subtitle-en"]

    assert File.read!(Path.join(OriginalArchive.archive_directory(watch.id), "media.mkv")) ==
             "original media bytes"

    assert {:ok, verified} = OriginalArchive.verify_relative(manifest_path, watch_id: watch.id)
    assert verified["watch_id"] == watch.id
  end

  test "editing the media in place leaves the saved original alone", %{watch: watch, directory: directory} do
    main = write!(Path.join(directory, "talk.mkv"), "original media bytes")
    assert {:ok, _} = OriginalArchive.publish(watch, media_item(%{media_filepath: main}))
    archived = Path.join(OriginalArchive.archive_directory(watch.id), "media.mkv")

    {:ok, device} = File.open(main, [:read, :write])
    IO.binwrite(device, "EDITED")
    File.close(device)

    assert File.read!(archived) == "original media bytes"
  end

  test "uses the clone when the filesystem can make one", %{watch: watch, directory: directory, tmp_dir: tmp_dir} do
    bin = Path.join(tmp_dir, "bin")
    File.mkdir_p!(bin)
    log = Path.join(tmp_dir, "cp.log")
    fake_cp = write!(Path.join(bin, "cp"), "#!/bin/sh\necho \"$1\" >> #{log}\nshift 2\nexec /bin/cp \"$1\" \"$2\"\n")
    File.chmod!(fake_cp, 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    main = write!(Path.join(directory, "talk.mkv"), "original media bytes")
    assert {:ok, %{manifest_path: manifest_path}} = OriginalArchive.publish(watch, media_item(%{media_filepath: main}))

    assert File.read!(log) == "--reflink=always\n"
    assert {:ok, _} = OriginalArchive.verify_relative(manifest_path, watch_id: watch.id)
  end

  test "a retry keeps the published archive instead of overwriting it", %{watch: watch, directory: directory} do
    main = write!(Path.join(directory, "talk.mkv"), "first artifact")
    item = media_item(%{media_filepath: main})

    assert {:ok, %{already_published: false}} = OriginalArchive.publish(watch, item)
    first_checksum = checksum(Path.join(OriginalArchive.archive_directory(watch.id), "media.mkv"))

    File.write!(main, "replacement artifact")

    assert {:ok, %{already_published: true}} = OriginalArchive.publish(watch, item)
    assert checksum(Path.join(OriginalArchive.archive_directory(watch.id), "media.mkv")) == first_checksum
  end

  test "fails closed when the main media is missing", %{watch: watch, directory: directory} do
    item = media_item(%{media_filepath: Path.join(directory, "missing.mp4")})

    assert {:error, :missing_main_media} = OriginalArchive.publish(watch, item)
    refute File.exists?(OriginalArchive.archive_directory(watch.id))
  end

  test "records a missing optional sidecar and ignores blank paths", %{watch: watch, directory: directory} do
    main = write!(Path.join(directory, "talk.mkv"), "bytes")

    item =
      media_item(%{
        media_filepath: main,
        thumbnail_filepath: Path.join(directory, "missing.jpg"),
        metadata_filepath: "",
        nfo_filepath: nil
      })

    assert {:ok, %{manifest: manifest}} = OriginalArchive.publish(watch, item)
    assert manifest["absent_roles"] == ["thumbnail"]
    assert Enum.map(manifest["files"], & &1["role"]) == ["media"]
  end

  test "rejects a symlinked source", %{watch: watch, directory: directory} do
    target = write!(Path.join(directory, "target.mkv"), "bytes")
    link = Path.join(directory, "link.mkv")
    File.ln_s!(target, link)

    assert {:error, {:source_is_symlink, "media"}} =
             OriginalArchive.publish(watch, media_item(%{media_filepath: link}))
  end

  test "rejects a symlinked archive root before creating any copy", %{watch: watch, directory: directory} do
    main = write!(Path.join(directory, "talk.mkv"), "first artifact")
    File.ln_s!(directory, OriginalArchive.root())

    assert {:error, {:archive_root_unavailable, :symlink_path_component}} =
             OriginalArchive.publish(watch, media_item(%{media_filepath: main}))

    assert File.read!(main) == "first artifact"
    assert File.ls!(directory) == ["talk.mkv"]
  end

  test "rejects a symlinked manifest even when its target has valid contents", %{watch: watch, directory: directory} do
    main = write!(Path.join(directory, "talk.mkv"), "first artifact")
    assert {:ok, %{manifest_path: relative}} = OriginalArchive.publish(watch, media_item(%{media_filepath: main}))
    manifest = OriginalArchive.manifest_path(watch.id)
    safe_copy = Path.join(directory, "saved-manifest.json")
    File.cp!(manifest, safe_copy)
    File.rm!(manifest)
    File.ln_s!(safe_copy, manifest)

    assert {:error, :symlink_path_component} = OriginalArchive.verify_relative(relative, watch_id: watch.id)
  end

  test "does not overwrite a reserved empty archive directory", %{watch: watch, directory: directory} do
    main = write!(Path.join(directory, "talk.mkv"), "first artifact")
    File.mkdir_p!(OriginalArchive.archive_directory(watch.id))

    assert {:error, {:archive_conflict, _}} = OriginalArchive.publish(watch, media_item(%{media_filepath: main}))
    assert File.read!(main) == "first artifact"
  end

  test "verify detects a tampered archive file", %{watch: watch, directory: directory} do
    main = write!(Path.join(directory, "talk.mkv"), "bytes")
    item = media_item(%{media_filepath: main})

    assert {:ok, %{manifest_path: manifest_path}} = OriginalArchive.publish(watch, item)
    File.write!(Path.join(OriginalArchive.archive_directory(watch.id), "media.mkv"), "tampered")

    assert {:error, :manifest_verification_failed} = OriginalArchive.verify_relative(manifest_path)
  end

  test "serving rejects a same-size changed saved original", %{watch: watch, directory: directory} do
    main = write!(Path.join(directory, "talk.mkv"), "original")
    item = media_item(%{media_filepath: main})
    assert {:ok, %{manifest_path: relative}} = OriginalArchive.publish(watch, item)
    saved = %{watch | original_manifest_path: relative, media_item_uuid: item.uuid}
    archive = Path.join(OriginalArchive.archive_directory(watch.id), "media.mkv")
    File.write!(archive, "tampered")

    assert {:error, :archive_file_unavailable} = OriginalArchive.file(saved, "media")
  end

  test "resolves only managed relative manifest paths" do
    assert {:ok, absolute} = OriginalArchive.resolve_manifest_path(".pinchflat-originals/7/manifest.json")
    assert String.ends_with?(absolute, ".pinchflat-originals/7/manifest.json")

    assert {:error, :invalid_manifest_path} = OriginalArchive.resolve_manifest_path("/etc/manifest.json")
    assert {:error, :invalid_manifest_path} = OriginalArchive.resolve_manifest_path("other/7/manifest.json")

    assert {:error, :invalid_manifest_path} =
             OriginalArchive.resolve_manifest_path(".pinchflat-originals/../7/manifest.json")
  end

  test "cleanup_temporary removes only that watch's unpublished directories", %{watch: watch} do
    root = OriginalArchive.root()
    File.mkdir_p!(root)
    owned = Path.join(root, ".preparing-#{watch.id}-one")
    other = Path.join(root, ".preparing-#{watch.id + 1}-two")
    File.mkdir_p!(owned)
    File.mkdir_p!(other)

    assert :ok = OriginalArchive.cleanup_temporary(watch.id)
    refute File.exists?(owned)
    assert File.exists?(other)
  end

  defp media_item(attrs) do
    struct(
      %MediaItem{
        id: System.unique_integer([:positive]),
        uuid: Ecto.UUID.generate(),
        media_id: "media-#{System.unique_integer([:positive])}",
        subtitle_filepaths: []
      },
      attrs
    )
  end

  defp write!(path, contents) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    path
  end

  defp checksum(path) do
    :sha256 |> :crypto.hash(File.read!(path)) |> Base.encode16(case: :lower)
  end

  test "summary and unhashed file lookup skip full-file hashing while verify_archive still catches corruption", %{
    watch: watch,
    directory: directory
  } do
    main = write!(Path.join(directory, "talk.mkv"), "original media bytes")
    item = media_item(%{media_filepath: main})
    watch = %{watch | media_item_uuid: item.uuid}

    assert {:ok, %{manifest_path: manifest_path, manifest: manifest}} = OriginalArchive.publish(watch, item)
    media_entry = Enum.find(manifest["files"], &(&1["role"] == "media"))

    published = %{
      watch
      | original_manifest_path: manifest_path,
        archive_state: "published",
        approved_active_files: %{
          "first" => %{
            "0" => %{"role" => "media", "sha256" => media_entry["sha256"], "size" => media_entry["size"]}
          }
        }
    }

    {:ok, absolute_manifest} = OriginalArchive.resolve_manifest_path(manifest_path)
    archived_media = Path.join(Path.dirname(absolute_manifest), media_entry["path"])

    # Corrupt a byte while keeping the exact byte length.
    corrupted = String.duplicate("x", byte_size("original media bytes"))
    File.write!(archived_media, corrupted)

    assert {:ok, summary} = OriginalArchive.summary(published)
    assert summary.files == 1
    assert {:ok, ^archived_media} = OriginalArchive.file(published, "media", verify_hash: false)

    # Full verification still catches same-size byte corruption.
    assert {:error, :manifest_verification_failed} = Pinchflat.MediaWatch.verify_archive(published)
    assert {:error, :archive_file_unavailable} = OriginalArchive.file(published, "media")
  end
end
