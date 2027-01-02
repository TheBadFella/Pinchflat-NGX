defmodule Pinchflat.Downloading.ReplacementGuardTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Media
  alias Pinchflat.MediaWatch
  alias Pinchflat.MediaWatch.OriginalArchive
  alias Pinchflat.MediaWatch.VersionComparison
  alias Pinchflat.Repo

  @sd [size: "320x180"]
  @hd [size: "640x360"]

  setup do
    stub(UserScriptRunnerMock, :run, fn _event, _item -> {:ok, "", 0} end)
    stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 10_000_000_000} end)
    stub(HTTPClientMock, :get, fn _url, _headers, _opts -> {:ok, ""} end)

    source = source_fixture(%{output_path_template_override: "/guard/{{ id }}.{{ ext }}"})
    media_id = "guard_#{System.unique_integer([:positive])}"
    path = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "guard/#{media_id}.mp4")
    File.mkdir_p!(Path.dirname(path))

    item =
      media_item_fixture(%{source_id: source.id, media_id: media_id, media_filepath: path})

    {:ok, item} = Media.update_media_item(item, %{media_downloaded_at: now_minus(1, :day)})

    on_exit(fn ->
      File.rm_rf(Path.dirname(path))
      File.rm_rf(OriginalArchive.root())
    end)

    %{item: item, source: source, path: path}
  end

  describe "automatic replacement" do
    test "accepts an upgrade", %{item: item, path: path} do
      video!(path, @sd)
      mock_download(item, &video!(&1, @hd))

      assert :ok = upgrade(item)

      assert File.read!(path) == staged_bytes()
      reloaded = Repo.reload!(item)
      assert reloaded.media_redownloaded_at
      refute reloaded.media_replacement_skipped_at
    end

    test "blocks a downgrade and does not queue it again", %{item: item, path: path} do
      due_for_redownload!(item)
      assert Enum.any?(Media.list_upgradeable_media_items(), &(&1.id == item.id))

      video!(path, @hd)
      before = File.read!(path)
      mock_download(item, &video!(&1, @sd))

      stub(UserScriptRunnerMock, :run, fn
        :media_downloaded, _item -> flunk("no script for a discarded download")
        _event, _item -> {:ok, "", 0}
      end)

      assert :ok = upgrade(item)

      assert File.read!(path) == before
      reloaded = Repo.reload!(item)
      assert reloaded.media_filepath == path
      assert reloaded.media_replacement_skipped_at
      refute reloaded.media_redownloaded_at
      refute reloaded.last_error
      refute Enum.any?(Media.list_upgradeable_media_items(), &(&1.id == item.id))
    end

    test "skips identical bytes", %{item: item, path: path} do
      video!(path, @sd)
      mock_download(item, &File.cp!(path, &1))

      assert :ok = upgrade(item)

      assert Repo.reload!(item).media_replacement_skipped_at
    end

    test "replaces an equivalent file for an unwatched item", %{item: item, path: path} do
      video!(path, @sd)
      mock_download(item, &video!(&1, @sd ++ [comment: "new"]))

      assert :ok = upgrade(item)

      assert File.read!(path) == staged_bytes()
    end

    test "takes a shorter file with a lower bit rate, as after a SponsorBlock cut", %{item: item, path: path} do
      video!(path, @sd ++ [seconds: 6, bitrate: "400k"])
      mock_download(item, &video!(&1, @sd ++ [seconds: 3, bitrate: "300k"]))
      {:ok, before} = VersionComparison.probe(path)

      assert :ok = upgrade(item)

      assert File.read!(path) == staged_bytes()
      {:ok, replaced} = VersionComparison.probe(path)
      assert String.to_integer(replaced.video["bit_rate"]) < 0.95 * String.to_integer(before.video["bit_rate"])
    end

    test "blocks a lower audio-only candidate", %{item: item, path: path} do
      audio!(path, "128k")
      before = File.read!(path)
      mock_download(item, &audio!(&1, "48k"))

      assert :ok = upgrade(item)

      assert File.read!(path) == before
    end

    test "protects a symlinked file", %{item: item, path: path} do
      video!(path <> ".real.mp4", @hd)
      File.ln_s!(path <> ".real.mp4", path)
      mock_download(item, &video!(&1, @sd))

      assert :ok = upgrade(item)

      assert {:ok, _} = File.read_link(path)
    end

    test "probes the files when the format columns are missing", %{item: item, path: path} do
      assert is_nil(item.video_height)
      video!(path, @hd)
      before = File.read!(path)
      mock_download(item, &video!(&1, @sd))

      assert :ok = upgrade(item)

      assert File.read!(path) == before
    end
  end

  describe "manual override and verification" do
    test "a forced redownload may replace with a lower quality file", %{item: item, path: path} do
      video!(path, @hd)
      mock_download(item, &video!(&1, @sd))

      assert :ok = force(item)

      assert File.read!(path) == staged_bytes()
    end

    test "an unreadable staged file never replaces a readable one", %{item: item, path: path} do
      video!(path, @sd)
      before = File.read!(path)
      mock_download(item, &File.write!(&1, "truncated"))

      assert {:error, :download_failed} = force(item)

      assert File.read!(path) == before
      assert Repo.reload!(item).last_error =~ "could not be read as media"
    end
  end

  describe "watched items" do
    setup %{item: item, source: source, path: path} do
      video!(path, @sd)

      profile =
        source
        |> Repo.preload(:media_profile)
        |> Map.fetch!(:media_profile)
        |> Ecto.Changeset.change(watch_window_days: 14)
        |> Repo.update!()

      %{watch: enroll!(item, %{source | media_profile: profile}), source: %{source | media_profile: profile}}
    end

    test "an equivalent file is discarded before any archive is made", %{item: item, path: path, watch: watch} do
      before = File.read!(path)
      mock_download(item, &video!(&1, @sd ++ [comment: "new"]))

      assert :ok = upgrade(item)

      assert File.read!(path) == before
      assert Repo.reload!(item).media_replacement_skipped_at
      assert Repo.reload!(watch).archive_state == "none"
      refute File.exists?(OriginalArchive.archive_directory(watch.id))
    end

    test "an equivalent audio-only file is discarded before any archive is made", context do
      %{item: item, path: path, watch: watch} = context
      audio!(path, "128k")
      before = File.read!(path)
      mock_download(item, &audio!(&1, "128k", "new"))

      assert :ok = upgrade(item)

      assert File.read!(path) == before
      assert Repo.reload!(item).media_replacement_skipped_at
      assert Repo.reload!(watch).archive_state == "none"
    end

    test "an MKV with a clearly higher average bit rate is accepted and the original archived", context do
      %{item: item, path: path, watch: watch, source: source} = context
      {item, path} = as_mkv!(item, path)
      video!(path, @sd ++ [seconds: 3, bitrate: "100k"])
      # A real completion records the bytes a replacement may overwrite.
      Repo.delete!(watch)
      watch = enroll!(item, source)
      before = File.read!(path)
      mock_download(item, &video!(&1, @sd ++ [seconds: 3, bitrate: "600k"]), %{}, "mkv")
      {:ok, probe} = VersionComparison.probe(path)
      refute probe.video["bit_rate"]

      assert :ok = upgrade(item)

      assert File.read!(path) == staged_bytes()
      refute Repo.reload!(item).media_replacement_skipped_at
      {:ok, original} = OriginalArchive.file(Repo.reload!(watch), "media")
      assert File.read!(original) == before
    end

    test "an MKV remux of the same content is discarded", context do
      %{item: item, path: path, watch: watch} = context
      {item, path} = as_mkv!(item, path)
      video!(path, @sd)
      before = File.read!(path)

      mock_download(item, &ffmpeg!(["-i", path, "-map", "0", "-c", "copy", "-metadata", "comment=new"], &1), %{}, "mkv")

      assert :ok = upgrade(item)

      assert File.read!(path) == before
      assert staged_bytes() != before
      assert Repo.reload!(item).media_replacement_skipped_at
      assert Repo.reload!(watch).archive_state == "none"
    end

    test "a trimmed video on a watch without visibility is discarded and the watch untouched", context do
      %{item: item, path: path, watch: watch} = context
      watch = without_visibility!(watch)
      before = File.read!(path)
      mock_download(item, &video!(&1, @hd), %{"duration" => 60})

      assert :ok = upgrade(item)

      assert File.read!(path) == before
      assert Repo.reload!(item).media_replacement_skipped_at
      assert Repo.reload!(watch) == watch
    end

    test "a forced redownload of a trimmed video is refused without touching a watch without visibility", context do
      %{item: item, path: path, watch: watch} = context
      watch = without_visibility!(watch)
      before = File.read!(path)
      mock_download(item, &video!(&1, @hd), %{"duration" => 60})

      assert {:ok, :non_retry} = force(item)

      assert File.read!(path) == before
      assert Repo.reload!(item).last_error =~ "length changed"
      refute Repo.reload!(item).media_replacement_skipped_at
      assert Repo.reload!(watch) == watch
    end

    test "a trimmed upstream video goes on hold, even when forced", %{item: item, path: path, watch: watch} do
      before = File.read!(path)
      mock_download(item, &video!(&1, @hd), %{"duration" => 60})

      assert {:ok, :non_retry} = force(item)

      assert File.read!(path) == before
      watch = Repo.reload!(watch)
      assert watch.hold_reason == "watch change: duration"
      assert watch.archive_state == "none"
      assert Repo.reload!(item).last_error =~ "length changed"
    end
  end

  defp enroll!(item, source) do
    {:ok, watch} = Pinchflat.MediaWatchFixtures.enroll_approved_watch(%{item | media_downloaded_at: nil}, source)
    now = DateTime.truncate(DateTime.utc_now(), :second)

    watch
    |> Ecto.Changeset.change(
      last_success_at: now,
      next_check_at: now,
      current_visibility: "public",
      baseline_upstream_duration_seconds: 90
    )
    |> Repo.update!()
  end

  defp as_mkv!(item, path) do
    path = Path.rootname(path) <> ".mkv"
    {:ok, item} = Media.update_media_item(item, %{media_filepath: path})

    {item, path}
  end

  defp without_visibility!(watch) do
    watch
    |> Ecto.Changeset.change(current_visibility: nil, baseline_visibility: nil)
    |> Repo.update!()

    Repo.reload!(watch)
  end

  defp due_for_redownload!(item) do
    item
    |> Repo.preload(source: :media_profile)
    |> Map.fetch!(:source)
    |> Map.fetch!(:media_profile)
    |> Ecto.Changeset.change(redownload_delay_days: 1)
    |> Repo.update!()

    two_days_ago = now_minus(2, :days) |> DateTime.truncate(:second)
    {:ok, _} = Media.update_media_item(item, %{uploaded_at: two_days_ago, media_downloaded_at: two_days_ago})
  end

  defp upgrade(item), do: perform_job(MediaDownloadWorker, %{id: item.id, quality_upgrade?: true})
  defp force(item), do: perform_job(MediaDownloadWorker, %{id: item.id, force: true})

  defp mock_download(item, write, extra \\ %{}, ext \\ "mp4") do
    stub(YtDlpRunnerMock, :run, fn
      _url, :download, opts, _template, _addl ->
        staged = Path.join(Path.dirname(Keyword.fetch!(opts, :output)), "#{item.media_id}.#{ext}")
        File.mkdir_p!(Path.dirname(staged))
        write.(staged)
        Process.put(:staged_bytes, File.read!(staged))

        metadata =
          :media_metadata
          |> render_parsed_metadata()
          |> Map.merge(%{
            "filepath" => staged,
            "duration" => 90,
            "infojson_filename" => nil,
            "requested_subtitles" => nil,
            "thumbnails" => nil
          })
          |> Map.merge(extra)

        {:ok, Phoenix.json_library().encode!(metadata)}

      _url, :get_downloadable_status, _opts, _template, _addl ->
        {:ok, "{}"}

      _url, :download_thumbnail, _opts, _template, _addl ->
        {:ok, ""}
    end)
  end

  defp staged_bytes, do: Process.get(:staged_bytes)

  defp video!(path, opts) do
    seconds = opts[:seconds] || 2
    bitrate = if opts[:bitrate], do: ["-b:v", opts[:bitrate]], else: []

    ffmpeg!(
      ["-f", "lavfi", "-i", "testsrc2=duration=#{seconds}:size=#{opts[:size]}:rate=10"] ++
        ["-f", "lavfi", "-i", "sine=duration=#{seconds}", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"] ++
        bitrate ++
        ["-metadata", "comment=#{opts[:comment] || "old"}"],
      path
    )
  end

  defp audio!(path, bitrate, comment \\ "old") do
    ffmpeg!(
      ["-f", "lavfi", "-i", "anoisesrc=duration=2:seed=1", "-c:a", "aac", "-b:a", bitrate] ++
        ["-metadata", "comment=#{comment}"],
      path
    )
  end

  defp ffmpeg!(args, path) do
    {_, 0} = System.cmd("ffmpeg", ["-y", "-v", "error"] ++ args ++ [path], stderr_to_stdout: true)
  end
end
