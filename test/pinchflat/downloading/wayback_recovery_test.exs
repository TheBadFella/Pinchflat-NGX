defmodule Pinchflat.Downloading.WaybackRecoveryTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Downloading.MediaDownloader
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Utils.CliUtils

  @video_id "CcTxty0yc6Q"
  @youtube_url "https://www.youtube.com/watch?v=#{@video_id}"
  @archive_url "https://web.archive.org/web/2oe_/http://wayback-fakeurl.archive.org/yt/#{@video_id}"
  @removed "ERROR: [youtube] #{@video_id}: This video has been removed by the uploader"

  setup do
    previous = Application.fetch_env(:pinchflat, :wayback_fallback_enabled)
    Application.put_env(:pinchflat, :wayback_fallback_enabled, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:pinchflat, :wayback_fallback_enabled, value)
        :error -> Application.delete_env(:pinchflat, :wayback_fallback_enabled)
      end
    end)

    stub(DiskSpaceCheckerMock, :available_bytes, fn _path -> {:ok, 1_000_000_000} end)
    stub(UserScriptRunnerMock, :run, fn _, _ -> {:ok, "", 0} end)
    stub(AppriseRunnerMock, :run, fn _, _ -> {:ok, "", 0} end)

    profile =
      media_profile_fixture(%{
        output_path_template: "Wayback-{{ media_item_id }}/Season {{ upload_year }}/{{ title }} [{{ id }}].{{ ext }}"
      })

    source =
      source_fixture(%{enabled: true, download_media: true, cookie_behaviour: :disabled, media_profile_id: profile.id})

    media =
      media_item_fixture(%{
        source_id: source.id,
        media_id: @video_id,
        original_url: @youtube_url,
        title: "Previously indexed title",
        uploaded_at: ~U[2015-07-26 00:00:00Z],
        playlist_index: 2,
        media_filepath: nil,
        media_downloaded_at: nil
      })

    directory = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "Wayback-#{media.id}")
    on_exit(fn -> File.rm_rf!(directory) end)
    %{media: media}
  end

  test "recovers a dateless archive stream through the download worker with the indexed name and date", %{media: media} do
    expect_archived_download(media)

    assert {:ok, task} = MediaDownloadWorker.kickoff_with_task(media, %{force: true})
    jobs = Oban.drain_queue(queue: :media_fetching)
    assert jobs.success == 1 and jobs.failure == 0, inspect(Repo.get!(Oban.Job, task.job_id).errors)
    saved = Repo.reload!(media)
    assert saved.uploaded_at == media.uploaded_at
    assert saved.title == media.title
    assert saved.original_url == media.original_url
    assert saved.playlist_index == media.playlist_index
    assert saved.media_downloaded_at
    assert saved.media_filepath == destination(media)
    assert File.read!(saved.media_filepath) == File.read!(media_filepath_fixture())
    assert File.regular?(Repo.preload(saved, :metadata).metadata.thumbnail_filepath)
  end

  test "leaves an existing file in the archive destination untouched", %{media: media} do
    path = destination(media)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "existing library file")
    expect_archived_download(media)

    assert {:error, :staging_unavailable, _} =
             MediaDownloader.download_for_media_item(media, skip_download_precheck: true)

    assert File.read!(path) == "existing library file"
    assert is_nil(Repo.reload!(media).media_filepath)
  end

  test "does not contact the archive for a YouTube rate limit", %{media: media} do
    expect(YtDlpRunnerMock, :run, fn @youtube_url, :download, _, _, _ ->
      {:error, "ERROR: [youtube] HTTP Error 429", 1}
    end)

    assert {:error, :download_failed, "ERROR: [youtube] HTTP Error 429"} =
             MediaDownloader.download_for_media_item(media, skip_download_precheck: true)

    assert is_nil(Repo.reload!(media).media_filepath)
  end

  test "reports a missing archive capture as the original YouTube removal", %{media: media} do
    expect(YtDlpRunnerMock, :run, fn @youtube_url, :download, _, _, _ -> {:error, @removed, 1} end)

    expect(YtDlpRunnerMock, :run, fn @archive_url, :inspect_wayback_capture, _, _, _ ->
      {:error, "The requested video is not archived or indexed", 1}
    end)

    assert {:error, :download_failed, @removed} =
             MediaDownloader.download_for_media_item(media, skip_download_precheck: true)

    refute File.exists?(destination(media))
  end

  test "reports archive rate limiting separately from a missing capture", %{media: media} do
    expect(YtDlpRunnerMock, :run, fn @youtube_url, :download, _, _, _ -> {:error, @removed, 1} end)

    expect(YtDlpRunnerMock, :run, fn @archive_url, :inspect_wayback_capture, _, _, _ ->
      {:error, "HTTP Error 429: Too Many Requests", 1}
    end)

    assert {:error, :download_failed, "Internet Archive: HTTP Error 429: Too Many Requests"} =
             MediaDownloader.download_for_media_item(media, skip_download_precheck: true)

    refute File.exists?(destination(media))
  end

  defp destination(media) do
    Path.join(
      Application.fetch_env!(:pinchflat, :media_directory),
      "Wayback-#{media.id}/Season 2015/Previously indexed title [#{@video_id}].mp4"
    )
  end

  defp expect_archived_download(media) do
    expect(YtDlpRunnerMock, :run, fn @youtube_url, :download, _, _, _ -> {:error, @removed, 1} end)

    expect(YtDlpRunnerMock, :run, fn @archive_url, :inspect_wayback_capture, opts, _, runner_opts ->
      assert :ignore_config in opts
      assert runner_opts[:isolated_config]
      refute runner_opts[:use_cookies]

      {:ok,
       Jason.encode!(%{
         "id" => @video_id,
         "extractor_key" => "YoutubeWebArchive",
         "extractor" => "web.archive:youtube",
         "title" => "Generic capture title",
         "formats" => [
           %{
             "format_id" => "22",
             "url" => "https://web.archive.org/recovered-stream.mp4",
             "ext" => "mp4",
             "protocol" => "https",
             "height" => 720,
             "width" => 1280,
             "vcodec" => "avc1",
             "acodec" => "aac",
             "http_headers" => %{"Cookie" => "fixture"},
             "fragments" => [%{"path" => "fixture"}]
           },
           %{"format_id" => "manifest", "url" => "https://web.archive.org/playlist.m3u8", "protocol" => "m3u8_native"}
         ]
       })}
    end)

    expect(YtDlpRunnerMock, :run, fn @archive_url, :download, opts, _, runner_opts ->
      assert :ignore_config in opts
      assert runner_opts[:isolated_config]
      refute runner_opts[:use_cookies]
      refute Keyword.has_key?(Enum.filter(opts, &is_tuple/1), :config_locations)

      info = opts |> Enum.filter(&is_tuple/1) |> Keyword.fetch!(:load_info_json) |> File.read!() |> Jason.decode!()
      assert info["title"] == media.title
      assert info["upload_date"] == "20150726"
      assert [%{"format_id" => "22"} = format] = info["formats"]
      refute Map.has_key?(format, "http_headers")
      refute Map.has_key?(format, "fragments")

      output_options =
        opts |> Enum.filter(&is_tuple/1) |> Keyword.take([:load_info_json, :output]) |> CliUtils.parse_options()

      {filename, 0} = System.cmd("yt-dlp", ["--ignore-config", "--simulate", "--print", "filename"] ++ output_options)
      path = String.trim(filename)
      File.mkdir_p!(Path.dirname(path))
      File.cp!(media_filepath_fixture(), path)
      {:ok, Jason.encode!(Map.merge(info, %{"filepath" => path, "duration" => 60, "height" => 720}))}
    end)
  end
end
