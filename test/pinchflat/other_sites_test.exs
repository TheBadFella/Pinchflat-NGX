defmodule Pinchflat.OtherSitesTest do
  use Pinchflat.DataCase, async: false

  import ExUnit.CaptureLog
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Downloading.QualityUpgradeCheck
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.OtherSites
  alias Pinchflat.OtherSites.SiteCookies
  alias Pinchflat.Settings.CookieFile
  alias Pinchflat.SlowIndexing.MediaCollectionIndexingWorker
  alias Pinchflat.Sources.Source

  @vimeo_url "https://www.vimeo.com/123456789"
  @vimeo_site_cookie ".vimeo.com\tTRUE\t/\tTRUE\t9999999999\tSESSION\tvimeo-site-secret\n"
  @global_cookie ".youtube.com\tTRUE\t/\tTRUE\t9999999999\tSESSION\tglobal-yt-secret\n"

  setup do
    base_dir =
      Path.join([
        System.tmp_dir!(),
        "other_sites_test",
        Integer.to_string(:erlang.unique_integer([:positive]))
      ])

    File.mkdir_p!(base_dir)
    original = Application.get_env(:pinchflat, :extras_directory)
    Application.put_env(:pinchflat, :extras_directory, base_dir)
    File.write!(CookieFile.filepath(), @global_cookie)
    stub(DiskSpaceCheckerMock, :available_bytes, fn _ -> {:ok, 10_000_000_000} end)

    on_exit(fn ->
      Application.put_env(:pinchflat, :extras_directory, original)
      File.rm_rf!(base_dir)
    end)

    {:ok, base_dir: base_dir}
  end

  test "drops the Bilibili English site prefix that yt-dlp does not recognise" do
    assert OtherSites.validate_url("https://www.bilibili.com/en/video/BV1cSUDzQEVo/") ==
             {:ok, "https://www.bilibili.com/video/BV1cSUDzQEVo/"}

    assert OtherSites.validate_url("https://example.com/en/video/1") == {:ok, "https://example.com/en/video/1"}
  end

  test "inspect_url and download use the site cookie snapshot and never the global file" do
    profile =
      media_profile_fixture(%{
        download_source_images: false,
        shorts_behaviour: :exclude,
        download_thumbnail: false,
        output_path_template: "{{ source_custom_name }}/{{ title }}.{{ ext }}"
      })

    assert :ok = SiteCookies.save("vimeo.com", @vimeo_site_cookie)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :inspect_url, _opts, _template, addl ->
      refute addl[:use_cookies]
      snapshot = Keyword.fetch!(addl, :cookies_filepath)
      assert File.read!(snapshot) == @vimeo_site_cookie
      refute snapshot == CookieFile.filepath()

      {:ok,
       Jason.encode!(%{
         id: "123456789",
         title: "Vimeo gated video",
         extractor_key: "Vimeo",
         webpage_url: @vimeo_url,
         duration: 95,
         upload_date: "20261201",
         channel: "Vimeo Creator",
         formats: [%{format_id: "720p", height: 720}]
       })}
    end)

    assert {:ok, preview} = OtherSites.inspect_url(@vimeo_url, "vimeo.com")
    assert {:ok, source} = OtherSites.download(preview, profile.id, "vimeo.com")
    assert source.cookie_site == "vimeo.com"
    assert source.cookie_behaviour == :disabled

    output = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "Vimeo gated video/Vimeo gated video.mp4")

    metadata = %{
      "id" => "123456789",
      "title" => "Vimeo gated video",
      "original_url" => @vimeo_url,
      "timestamp" => 1_796_139_785,
      "duration" => 95,
      "aspect_ratio" => 1.77,
      "filename" => output,
      "filepath" => output,
      "ext" => "mp4",
      "live_status" => nil,
      "availability" => "public"
    }

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :get_media_attributes_for_collection, _opts, _template, addl ->
      refute addl[:use_cookies]
      snapshot = Keyword.fetch!(addl, :cookies_filepath)
      assert File.read!(snapshot) == @vimeo_site_cookie
      {:ok, Jason.encode!(metadata)}
    end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download, _opts, _template, addl ->
      refute addl[:use_cookies]
      snapshot = Keyword.fetch!(addl, :cookies_filepath)
      assert File.read!(snapshot) == @vimeo_site_cookie
      File.mkdir_p!(Path.dirname(output))
      File.write!(output, "vimeo-media-bytes")
      {:ok, Jason.encode!(metadata)}
    end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download_thumbnail, _opts, _template, addl ->
      refute addl[:use_cookies]
      snapshot = Keyword.fetch!(addl, :cookies_filepath)
      assert File.read!(snapshot) == @vimeo_site_cookie
      {:ok, ""}
    end)

    stub(UserScriptRunnerMock, :run, fn _, _ -> {:ok, "", 0} end)
    stub(HTTPClientMock, :get, fn _, _, _ -> {:ok, ""} end)
    stub(AppriseRunnerMock, :run, fn _, _ -> {:ok, ""} end)

    assert :ok = perform_job(MediaCollectionIndexingWorker, %{id: source.id})
    item = Repo.get_by!(MediaItem, source_id: source.id)
    assert :ok = perform_job(MediaDownloadWorker, %{id: item.id})

    completed = Repo.reload!(item)
    assert completed.media_filepath == output
    assert File.read!(output) == "vimeo-media-bytes"
  end

  test "precheck, retry, redownload, and quality check each pass a fresh snapshot of the site cookie file" do
    profile =
      media_profile_fixture(%{
        download_source_images: false,
        download_thumbnail: false,
        preferred_resolution: :"1080p",
        output_path_template: "{{ source_custom_name }}/{{ title }}.{{ ext }}"
      })

    assert :ok = SiteCookies.save("vimeo.com", @vimeo_site_cookie)

    preview = %{
      id: "987",
      site: "Vimeo",
      url: @vimeo_url,
      title: "Vimeo upgrade",
      downloadable?: true
    }

    assert {:ok, source} = OtherSites.download(preview, profile.id, "vimeo.com")

    output = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "Vimeo upgrade/Vimeo upgrade.mp4")

    metadata = %{
      "id" => "987",
      "title" => "Vimeo upgrade",
      "original_url" => @vimeo_url,
      "timestamp" => 1_796_139_785,
      "duration" => 95,
      "aspect_ratio" => 1.77,
      "filename" => output,
      "filepath" => output,
      "ext" => "mp4",
      "live_status" => nil,
      "availability" => "public"
    }

    stub(UserScriptRunnerMock, :run, fn _, _ -> {:ok, "", 0} end)
    stub(HTTPClientMock, :get, fn _, _, _ -> {:ok, ""} end)
    stub(AppriseRunnerMock, :run, fn _, _ -> {:ok, ""} end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :get_media_attributes_for_collection, _opts, _template, addl ->
      refute addl[:use_cookies]
      assert File.read!(Keyword.fetch!(addl, :cookies_filepath)) == @vimeo_site_cookie
      {:ok, Jason.encode!(metadata)}
    end)

    assert :ok = perform_job(MediaCollectionIndexingWorker, %{id: source.id})
    item = Repo.get_by!(MediaItem, source_id: source.id)

    # First download attempt with precheck enabled fails, verifying separate snapshots for precheck and download.
    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :get_downloadable_status, _opts, _template, addl ->
      refute addl[:use_cookies]
      snapshot = Keyword.fetch!(addl, :cookies_filepath)
      assert File.read!(snapshot) == @vimeo_site_cookie
      File.write!(snapshot, "mutated-by-precheck")
      {:ok, "{}"}
    end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download, _opts, _template, addl ->
      refute addl[:use_cookies]
      snapshot = Keyword.fetch!(addl, :cookies_filepath)
      assert File.read!(snapshot) == @vimeo_site_cookie
      {:error, "temporary network error", 1}
    end)

    assert {:error, :download_failed, "temporary network error"} =
             Pinchflat.Downloading.MediaDownloader.download_for_media_item(item)

    # Retry succeeds via MediaDownloadWorker.
    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download, _opts, _template, addl ->
      refute addl[:use_cookies]
      assert File.read!(Keyword.fetch!(addl, :cookies_filepath)) == @vimeo_site_cookie
      File.mkdir_p!(Path.dirname(output))
      File.write!(output, "initial-vimeo-bytes")
      {:ok, Jason.encode!(metadata)}
    end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download_thumbnail, _opts, _template, addl ->
      refute addl[:use_cookies]
      assert File.read!(Keyword.fetch!(addl, :cookies_filepath)) == @vimeo_site_cookie
      {:ok, ""}
    end)

    assert :ok = perform_job(MediaDownloadWorker, %{id: item.id, reset_last_error: true})

    item =
      item
      |> Repo.reload!()
      |> Ecto.Changeset.change(video_height: 720)
      |> Repo.update!()

    assert File.read!(output) == "initial-vimeo-bytes"

    # Quality check + forced redownload both use the site cookie snapshot.
    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :check_formats, _opts, _template, addl ->
      refute addl[:use_cookies]
      assert File.read!(Keyword.fetch!(addl, :cookies_filepath)) == @vimeo_site_cookie

      {:ok,
       Jason.encode!(%{
         height: 1080,
         vcodec: "avc1",
         acodec: "mp4a",
         formats: [%{height: 1080, vcodec: "avc1", acodec: "mp4a"}]
       })}
    end)

    assert :queued = QualityUpgradeCheck.check(item)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download, opts, _template, addl ->
      refute addl[:use_cookies]
      assert File.read!(Keyword.fetch!(addl, :cookies_filepath)) == @vimeo_site_cookie
      target_path = Path.join(Path.dirname(Keyword.fetch!(opts, :output)), Path.basename(output))
      File.mkdir_p!(Path.dirname(target_path))
      File.write!(target_path, "redownloaded-vimeo-bytes")
      {:ok, Jason.encode!(%{metadata | "filename" => target_path, "filepath" => target_path})}
    end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download_thumbnail, _opts, _template, addl ->
      refute addl[:use_cookies]
      assert File.read!(Keyword.fetch!(addl, :cookies_filepath)) == @vimeo_site_cookie
      {:ok, ""}
    end)

    assert :ok = perform_job(MediaDownloadWorker, %{id: item.id, force: true})
    assert File.read!(output) == "redownloaded-vimeo-bytes"
  end

  test "removed site cookie file runs without cookies, warns naming the site without contents, and preserves cookie_site" do
    profile =
      media_profile_fixture(%{
        download_source_images: false,
        download_thumbnail: false,
        output_path_template: "{{ source_custom_name }}/{{ title }}.{{ ext }}"
      })

    assert :ok = SiteCookies.save("vimeo.com", @vimeo_site_cookie)

    preview = %{
      id: "removed-cookie-vid",
      site: "Vimeo",
      url: @vimeo_url,
      title: "Vimeo video",
      downloadable?: true
    }

    assert {:ok, source} = OtherSites.download(preview, profile.id, "vimeo.com")
    assert :ok = SiteCookies.delete("vimeo.com")
    assert Repo.reload!(source).cookie_site == "vimeo.com"

    output = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "Vimeo video/Vimeo video.mp4")

    metadata = %{
      "id" => "removed-cookie-vid",
      "title" => "Vimeo video",
      "original_url" => @vimeo_url,
      "timestamp" => 1_796_139_785,
      "duration" => 60,
      "aspect_ratio" => 1.77,
      "filename" => output,
      "filepath" => output,
      "ext" => "mp4",
      "live_status" => nil,
      "availability" => "public"
    }

    stub(UserScriptRunnerMock, :run, fn _, _ -> {:ok, "", 0} end)
    stub(HTTPClientMock, :get, fn _, _, _ -> {:ok, ""} end)
    stub(AppriseRunnerMock, :run, fn _, _ -> {:ok, ""} end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :get_media_attributes_for_collection, _opts, _template, addl ->
      assert addl[:use_cookies] == false
      refute Keyword.has_key?(addl, :cookies_filepath)
      {:ok, Jason.encode!(metadata)}
    end)

    index_log =
      with_warning_logs(fn ->
        assert :ok = perform_job(MediaCollectionIndexingWorker, %{id: source.id})
      end)

    assert index_log =~ "vimeo.com"
    refute index_log =~ "vimeo-site-secret"
    refute index_log =~ "global-yt-secret"

    item = Repo.get_by!(MediaItem, source_id: source.id)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download, _opts, _template, addl ->
      assert addl[:use_cookies] == false
      refute Keyword.has_key?(addl, :cookies_filepath)
      File.mkdir_p!(Path.dirname(output))
      File.write!(output, "no-cookie-vimeo-bytes")
      {:ok, Jason.encode!(metadata)}
    end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download_thumbnail, _opts, _template, addl ->
      assert addl[:use_cookies] == false
      refute Keyword.has_key?(addl, :cookies_filepath)
      {:ok, ""}
    end)

    download_log =
      with_warning_logs(fn ->
        assert :ok = perform_job(MediaDownloadWorker, %{id: item.id})
      end)

    assert download_log =~ "vimeo.com"
    refute download_log =~ "vimeo-site-secret"
    refute download_log =~ "global-yt-secret"

    # Re-uploading site cookies restores cookie usage because cookie_site was preserved.
    assert :ok = SiteCookies.save("vimeo.com", @vimeo_site_cookie)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download, opts, _template, addl ->
      refute addl[:use_cookies]
      assert File.read!(Keyword.fetch!(addl, :cookies_filepath)) == @vimeo_site_cookie
      target_path = Path.join(Path.dirname(Keyword.fetch!(opts, :output)), Path.basename(output))
      File.mkdir_p!(Path.dirname(target_path))
      File.write!(target_path, "restored-cookie-vimeo-bytes")
      {:ok, Jason.encode!(%{metadata | "filename" => target_path, "filepath" => target_path})}
    end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download_thumbnail, _opts, _template, addl ->
      refute addl[:use_cookies]
      assert File.read!(Keyword.fetch!(addl, :cookies_filepath)) == @vimeo_site_cookie
      {:ok, ""}
    end)

    assert :ok = perform_job(MediaDownloadWorker, %{id: item.id, force: true})
    assert File.read!(output) == "restored-cookie-vimeo-bytes"
  end

  test "existing one-off source with cookie_behaviour :all_operations and no cookie_site still uses global cookies" do
    profile = media_profile_fixture(%{download_source_images: false, download_thumbnail: false})

    legacy_source =
      source_fixture(%{
        media_profile_id: profile.id,
        collection_type: :video,
        collection_id: "yt-dlp:legacy-one-off",
        original_url: @vimeo_url,
        cookie_behaviour: :all_operations,
        cookie_site: nil
      })

    assert legacy_source.cookie_site == nil
    assert legacy_source.cookie_behaviour == :all_operations

    output = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "Legacy/Legacy.mp4")

    metadata = %{
      "id" => "legacy-vid",
      "title" => "Legacy",
      "original_url" => @vimeo_url,
      "timestamp" => 1_796_139_785,
      "duration" => 60,
      "aspect_ratio" => 1.77,
      "filename" => output,
      "filepath" => output,
      "ext" => "mp4",
      "live_status" => nil,
      "availability" => "public"
    }

    stub(UserScriptRunnerMock, :run, fn _, _ -> {:ok, "", 0} end)
    stub(HTTPClientMock, :get, fn _, _, _ -> {:ok, ""} end)
    stub(AppriseRunnerMock, :run, fn _, _ -> {:ok, ""} end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :get_media_attributes_for_collection, _opts, _template, addl ->
      assert addl[:use_cookies] == true
      refute Keyword.has_key?(addl, :cookies_filepath)
      {:ok, Jason.encode!(metadata)}
    end)

    result = perform_job(MediaCollectionIndexingWorker, %{id: legacy_source.id})
    assert result == :ok or match?({:ok, _}, result)
    item = Repo.get_by!(MediaItem, source_id: legacy_source.id)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download, _opts, _template, addl ->
      assert addl[:use_cookies] == true
      refute Keyword.has_key?(addl, :cookies_filepath)
      File.mkdir_p!(Path.dirname(output))
      File.write!(output, "legacy-bytes")
      {:ok, Jason.encode!(metadata)}
    end)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :download_thumbnail, _opts, _template, addl ->
      assert addl[:use_cookies] == true
      refute Keyword.has_key?(addl, :cookies_filepath)
      {:ok, ""}
    end)

    assert :ok = perform_job(MediaDownloadWorker, %{id: item.id})
  end

  test "YouTube source ignores cookie_site and keeps global cookie behaviour" do
    profile = media_profile_fixture(%{download_source_images: false, download_thumbnail: false})
    assert :ok = SiteCookies.save("youtube.com", @vimeo_site_cookie)

    youtube_source =
      source_fixture(%{
        media_profile_id: profile.id,
        cookie_behaviour: :all_operations,
        cookie_site: "youtube.com"
      })

    assert is_nil(youtube_source.cookie_site)
    assert youtube_source.cookie_behaviour == :all_operations

    stub(UserScriptRunnerMock, :run, fn _, _ -> {:ok, "", 0} end)
    stub(HTTPClientMock, :get, fn _, _, _ -> {:ok, ""} end)
    stub(AppriseRunnerMock, :run, fn _, _ -> {:ok, ""} end)

    expect(YtDlpRunnerMock, :run, 3, fn _url, :get_media_attributes_for_collection, _opts, _template, addl ->
      assert addl[:use_cookies] == true
      refute Keyword.has_key?(addl, :cookies_filepath)
      {:ok, ""}
    end)

    result = perform_job(MediaCollectionIndexingWorker, %{id: youtube_source.id})
    assert result == :ok or match?({:ok, _}, result)
  end

  test "OtherSites source changeset validates cookie_site hostname" do
    profile = media_profile_fixture()

    changeset =
      Source.changeset(
        %Source{},
        %{
          collection_type: :video,
          collection_id: "yt-dlp:test",
          collection_name: "Test",
          custom_name: "Test",
          original_url: @vimeo_url,
          media_profile_id: profile.id,
          cookie_site: "../etc"
        },
        :pre_insert
      )

    refute changeset.valid?
    assert errors_on(changeset).cookie_site == ["must be a valid hostname"]
  end

  defp with_warning_logs(fun) do
    previous_level = Logger.level()
    Logger.configure(level: :warning)

    try do
      capture_log([level: :warning], fun)
    after
      Logger.configure(level: previous_level)
    end
  end
end
