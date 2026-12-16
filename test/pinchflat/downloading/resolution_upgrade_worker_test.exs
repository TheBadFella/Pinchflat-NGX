defmodule Pinchflat.Downloading.ResolutionUpgradeWorkerTest do
  use Pinchflat.DataCase

  import Mox
  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Downloading.ResolutionUpgradeWorker
  alias Pinchflat.Metadata.MetadataFileHelpers
  alias Pinchflat.Sources.SourceActions

  setup :verify_on_exit!

  setup do
    profile = media_profile_fixture(%{preferred_resolution: :"2160p"})
    {:ok, source: source_fixture(%{media_profile_id: profile.id})}
  end

  test "re-downloads only videos where a resolution closer to the preference is now offered", %{source: source} do
    Pinchflat.Settings.set(video_codec_preference: "")
    Pinchflat.Settings.set(audio_codec_preference: "")
    closer_offered = downloaded_item(source, %{video_height: 1080})
    nothing_better = downloaded_item(source, %{video_height: 1080})
    already_at_target = downloaded_item(source, %{video_height: 2160})
    not_downloaded = media_item_fixture(%{source_id: source.id, media_filepath: nil})
    older_download = downloaded_item(source, %{video_height: nil})
    store_info(older_download, %{"height" => 720, "vcodec" => "avc1.4d401f"})

    offered = %{
      closer_offered.original_url => [1080, 1440],
      nothing_better.original_url => [720, 1080],
      older_download.original_url => [720, 1080]
    }

    expect(YtDlpRunnerMock, :run, 3, fn url, :check_formats, opts, "%(.{height,vcodec,acodec,formats})j", _addl ->
      assert :simulate in opts
      heights = Map.fetch!(offered, url)
      formats = Enum.map(heights, &%{"height" => &1, "vcodec" => "avc1.640028"})
      {:ok, Phoenix.json_library().encode!(%{"formats" => formats, "height" => Enum.max(heights)})}
    end)

    perform_job(ResolutionUpgradeWorker, %{id: source.id})

    assert_enqueued(worker: MediaDownloadWorker, args: %{id: closer_offered.id, quality_upgrade?: true})
    assert_enqueued(worker: MediaDownloadWorker, args: %{id: older_download.id, quality_upgrade?: true})

    for item <- [nothing_better, already_at_target, not_downloaded] do
      refute_enqueued(worker: MediaDownloadWorker, args: %{id: item.id})
    end

    assert Repo.reload!(closer_offered).max_available_height == 1440
    assert Repo.reload!(older_download).video_height == 720
    assert Repo.reload!(nothing_better).max_available_height == 1080
  end

  test "uses the selected codec at the same resolution and skips no-op or worse selections", %{source: source} do
    Pinchflat.Settings.set(video_codec_preference: "vp9,avc,av1")
    initial_dir = Application.get_env(:pinchflat, :yt_dlp_app_plugin_dir)
    Application.put_env(:pinchflat, :yt_dlp_app_plugin_dir, Path.expand("docker/yt-dlp-app-plugins"))

    on_exit(fn ->
      if initial_dir,
        do: Application.put_env(:pinchflat, :yt_dlp_app_plugin_dir, initial_dir),
        else: Application.delete_env(:pinchflat, :yt_dlp_app_plugin_dir)
    end)

    older = downloaded_item(source, %{video_height: 2160, video_codec: "av01.0.08M.08"})
    already_preferred = downloaded_item(source, %{video_height: 2160, video_codec: "avc1.640028"})
    not_selected = downloaded_item(source, %{video_height: 2160, video_codec: "vp09.00.51.08"})

    expect(YtDlpRunnerMock, :run, 3, fn _url, :check_formats, opts, "%(.{height,vcodec,acodec,formats})j", _addl ->
      assert opts[:format_sort] == "res:2160"
      assert opts[:use_postprocessor] =~ "video=vp9,avc,av1"

      selected = %{"height" => 2160, "vcodec" => "avc1.640028", "acodec" => "mp4a.40.2"}
      {:ok, Phoenix.json_library().encode!(Map.put(selected, "formats", [selected]))}
    end)

    assert :ok = perform_job(ResolutionUpgradeWorker, %{id: source.id})
    assert_enqueued(worker: MediaDownloadWorker, args: %{id: older.id, quality_upgrade?: true})
    refute_enqueued(worker: MediaDownloadWorker, args: %{id: already_preferred.id})
    refute_enqueued(worker: MediaDownloadWorker, args: %{id: not_selected.id})
  end

  test "retries a sign-in challenge with cookies before queuing a codec upgrade" do
    Pinchflat.Settings.set(video_codec_preference: "vp9")
    profile = media_profile_fixture(preferred_resolution: :"720p", video_codec_preference: "avc")
    source = source_fixture(media_profile_id: profile.id, cookie_behaviour: :when_needed)
    item = downloaded_item(source, %{video_height: 720, video_codec: "vp9", audio_codec: "mp4a.40.2"})
    url = item.original_url

    expect(YtDlpRunnerMock, :run, fn ^url, :check_formats, options, _template, runner_opts ->
      assert options[:format_sort] =~ "avc"
      assert runner_opts[:use_cookies] == false
      {:error, "Sign in to confirm you're not a bot", 1}
    end)

    expect(YtDlpRunnerMock, :run, fn ^url, :check_formats, options, _template, runner_opts ->
      assert options[:format_sort] =~ "avc"
      assert runner_opts[:use_cookies] == true
      selected = %{"height" => 720, "vcodec" => "avc1.64001f", "acodec" => "mp4a.40.2"}
      {:ok, Phoenix.json_library().encode!(Map.put(selected, "formats", [selected]))}
    end)

    assert {:ok, _task} = SourceActions.kickoff(:upgrade_resolution, source)
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :media_fetching)
    assert_enqueued(worker: MediaDownloadWorker, args: %{id: item.id, quality_upgrade?: true})
    assert Repo.reload!(item).video_codec == "vp9"
  end

  test "keeps a video when its formats cannot be checked" do
    profile = media_profile_fixture(preferred_resolution: :"2160p")
    source = source_fixture(media_profile_id: profile.id, cookie_behaviour: :when_needed)
    item = downloaded_item(source, %{video_height: 1080})
    expect(YtDlpRunnerMock, :run, fn _url, :check_formats, _opts, _template, _addl -> {:error, "HTTP 429", 1} end)

    assert :ok = perform_job(ResolutionUpgradeWorker, %{id: source.id})
    refute_enqueued(worker: MediaDownloadWorker, args: %{id: item.id})
  end

  test "does nothing for audio-only profiles" do
    profile = media_profile_fixture(%{preferred_resolution: :audio})
    source = source_fixture(%{media_profile_id: profile.id})
    downloaded_item(source, %{video_height: 360})

    assert :ok = perform_job(ResolutionUpgradeWorker, %{id: source.id})
  end

  test "is queued from the source actions", %{source: source} do
    assert {:ok, _task} = SourceActions.kickoff(:upgrade_resolution, source)
    assert_enqueued(worker: ResolutionUpgradeWorker, args: %{id: source.id})
  end

  defp downloaded_item(source, attrs) do
    media_item_fixture(
      Map.merge(%{source_id: source.id, media_filepath: "/tmp/test/media/#{Ecto.UUID.generate()}.mp4"}, attrs)
    )
  end

  defp store_info(media_item, info) do
    path = MetadataFileHelpers.compress_and_store_metadata_for(media_item, info)

    Repo.insert!(%Pinchflat.Metadata.MediaMetadata{
      media_item_id: media_item.id,
      metadata_filepath: path,
      thumbnail_filepath: path
    })
  end
end
