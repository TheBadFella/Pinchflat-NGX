defmodule PinchflatWeb.OtherSitesLiveTest do
  use PinchflatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Pinchflat.ProfilesFixtures
  import Pinchflat.MediaFixtures

  alias Pinchflat.Sources.Source
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.OtherSites
  alias Pinchflat.OtherSites.SiteCookies
  alias Pinchflat.Settings.CookieFile
  alias Pinchflat.SlowIndexing.MediaCollectionIndexingWorker
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias PinchflatWeb.OtherSitesLive

  @url "https://peertube.tv/w/4eH6tFEYkW5yapWKMpLUbS"
  @vimeo_url "https://www.vimeo.com/123456789"
  @vimeo_cookie ".vimeo.com\tTRUE\t/\tTRUE\t9999999999\tSESSION\tvimeo-live-secret\n"
  @vimeo_cookie_replaced ".vimeo.com\tTRUE\t/\tTRUE\t9999999999\tSESSION\tvimeo-replaced-secret\n"
  @global_cookie ".youtube.com\tTRUE\t/\tTRUE\t9999999999\tSESSION\tglobal-yt-secret\n"

  setup :set_mox_global

  setup do
    base_dir =
      Path.join([
        System.tmp_dir!(),
        "other_sites_live_test",
        Integer.to_string(:erlang.unique_integer([:positive]))
      ])

    File.mkdir_p!(base_dir)
    original = Application.get_env(:pinchflat, :extras_directory)
    Application.put_env(:pinchflat, :extras_directory, base_dir)
    File.write!(CookieFile.filepath(), @global_cookie)

    on_exit(fn ->
      Application.put_env(:pinchflat, :extras_directory, original)
      File.rm_rf!(base_dir)
    end)

    {:ok, base_dir: base_dir}
  end

  test "URL validation rejects malformed ports, credentials and non-HTTP URLs" do
    for url <- ["https://example.com:bad/video", "https://example.com:999999/video", "file:///etc/passwd", "not a URL"] do
      assert {:error, :invalid_url} = OtherSites.validate_url(url)
    end

    assert {:error, :credentials_in_url} = OtherSites.validate_url("https://name:password@example.com/video")
    assert {:ok, "https://peertube.tv/w/example"} = OtherSites.validate_url("https://PEERTUBE.TV/w/example#fragment")
  end

  test "fetch previews a PeerTube video before creating a source", %{conn: conn} do
    profile =
      media_profile_fixture(%{
        download_source_images: false,
        shorts_behaviour: :exclude,
        download_thumbnail: false,
        output_path_template: "{{ source_custom_name }}/{{ title }}.{{ ext }}"
      })

    expect(YtDlpRunnerMock, :run, fn @url, :inspect_url, opts, _, _ ->
      assert :no_playlist in opts
      assert :flat_playlist in opts

      {:ok,
       Jason.encode!(%{
         id: "4eH6tFEYkW5yapWKMpLUbS",
         title: "PeerTube example",
         extractor_key: "PeerTube",
         webpage_url: @url,
         duration: 357,
         upload_date: "20261201",
         channel: "Example channel",
         formats: [%{format_id: "360p", height: 360}]
       })}
    end)

    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    view |> form("#other-sites-form", %{url: @url}) |> render_submit()
    assert render_async(view) =~ "PeerTube example"
    assert has_element?(view, "#other-sites-download")
    assert Repo.aggregate(Source, :count) == 0
    render_click(view, "download")
    assert [%Source{original_url: @url, index_frequency_minutes: 0, fast_index: false}] = Repo.all(Source)
    assert has_element?(view, "#other-sites-destination")
    refute has_element?(view, "#other-sites-download")

    source = Repo.get_by!(Source, media_profile_id: profile.id)
    assert source.custom_name == "PeerTube example"
    assert_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})

    output = Path.join(Application.fetch_env!(:pinchflat, :media_directory), "PeerTube example/PeerTube example.mp4")

    metadata = %{
      "id" => "4eH6tFEYkW5yapWKMpLUbS",
      "title" => "PeerTube example",
      "original_url" => @url,
      "timestamp" => 1_796_139_785,
      "duration" => 120,
      "aspect_ratio" => 0.5,
      "filename" => output,
      "filepath" => output,
      "ext" => "mp4",
      "live_status" => nil,
      "availability" => "public"
    }

    stub(YtDlpRunnerMock, :run, fn
      @url, :get_media_attributes_for_collection, opts, _, _ ->
        assert :no_playlist in opts
        {:ok, Jason.encode!(metadata)}

      @url, :get_downloadable_status, _, _, _ ->
        {:ok, "{}"}

      @url, :download, opts, _, _ ->
        assert :no_playlist in opts
        refute Keyword.has_key?(opts, :sponsorblock_remove)
        refute Keyword.has_key?(opts, :sponsorblock_mark)
        File.mkdir_p!(Path.dirname(output))
        File.write!(output, "fixture-backed PeerTube media")
        {:ok, Jason.encode!(metadata)}

      @url, :download_thumbnail, _, _, _ ->
        {:ok, ""}
    end)

    stub(UserScriptRunnerMock, :run, fn _, _ -> {:ok, "", 0} end)
    stub(HTTPClientMock, :get, fn _, _, _ -> {:ok, ""} end)
    stub(AppriseRunnerMock, :run, fn _, _ -> {:ok, ""} end)

    assert :ok = perform_job(MediaCollectionIndexingWorker, %{id: source.id})
    item = Repo.get_by!(MediaItem, source_id: source.id)
    assert item.predicted_media_filepath == output
    assert item.short_form_content == false
    assert item.uploaded_at == ~U[2026-12-01 15:43:05Z]
    assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => item.id})
    assert :ok = perform_job(MediaDownloadWorker, %{id: item.id})
    completed = Repo.reload!(item)
    assert completed.media_filepath == output
    assert completed.media_downloaded_at != nil
    assert File.read!(output) == "fixture-backed PeerTube media"
  end

  test "editing the URL invalidates a fetched preview", %{conn: conn} do
    media_profile_fixture()
    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    view |> form("#other-sites-form", %{url: "file:///etc/passwd"}) |> render_submit()
    assert render(view) =~ "HTTP or HTTPS"
    refute has_element?(view, "#other-sites-download")
  end

  test "Sources opens Quick Download without leaving the page", %{conn: conn} do
    media_profile_fixture()
    Pinchflat.Settings.set(onboarding: false)
    html = conn |> get("/sources") |> html_response(200)
    assert html =~ "Quick Download"
    assert String.contains?(html, "sources-quick-download")
    {:ok, quick, _} = live_isolated(conn, PinchflatWeb.Browse.BrowseLive, session: %{"quick_download_only" => true})
    quick |> element("#sources-quick-download") |> render_click()
    assert has_element?(quick, "#paste-url-dialog")
    refute has_element?(quick, "#browse_query")
    quick |> element("#close-paste-url-button") |> render_click()
    refute has_element?(quick, "#paste-url-dialog")
  end

  test "Sources Quick Download keeps the new toast and its library destination", %{conn: conn} do
    media_profile_fixture()

    expect(YoutubeBrowserProviderMock, :get_video_details, fn "dQw4w9WgXcQ", _ ->
      {:ok, %{id: "dQw4w9WgXcQ", title: "Quick download example", duration: 120}}
    end)

    {:ok, quick, _} = live_isolated(conn, PinchflatWeb.Browse.BrowseLive, session: %{"quick_download_only" => true})
    quick |> element("#sources-quick-download") |> render_click()
    quick |> form("#paste_url_form", %{url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"}) |> render_submit()
    assert render_async(quick) =~ "Quick download example"
    quick |> element("#paste-download-button") |> render_click()
    refute has_element?(quick, "#paste-url-dialog")
    assert has_element?(quick, ".theme-toast-stack [id^='browse-flash-info-']")
    assert has_element?(quick, "#paste-download-destination[href='/sources?type=videos']")
  end

  test "duplicate videos link to the existing source and different sites keep distinct IDs" do
    profile = media_profile_fixture()
    preview = %{id: "123", site: "PeerTube", url: @url, title: "Example", downloadable?: true}
    assert {:ok, source} = OtherSites.download(preview, profile.id)
    assert {:error, {:already_added, same}} = OtherSites.download(preview, profile.id)
    assert same.id == source.id

    assert {:ok, other} =
             OtherSites.download(%{preview | site: "Nebula", url: "https://nebula.tv/videos/example"}, profile.id)

    refute source.collection_id == other.collection_id
    refute source.collection_id == "123"
  end

  test "an experimental source keeps its site identity when editing settings" do
    profile = media_profile_fixture()
    preview = %{id: "123", site: "PeerTube", url: @url, title: "Example", downloadable?: true}
    assert {:ok, source} = OtherSites.download(preview, profile.id)

    assert {:ok, renamed} =
             Pinchflat.Sources.update_source(source, %{custom_name: "My video"}, run_post_commit_tasks: false)

    assert renamed.collection_id == source.collection_id

    stub(YtDlpRunnerMock, :run, fn _, :get_source_details, _, _, _ ->
      {:ok, Jason.encode!(%{id: "123", title: "Another video"})}
    end)

    assert {:error, changeset} =
             Pinchflat.Sources.update_source(renamed, %{
               original_url: "https://nebula.tv/videos/example",
               source_type: :video
             })

    assert Pinchflat.DataCase.errors_on(changeset).original_url == [
             "Add a different video from Other Websites instead of changing this source URL."
           ]

    assert Repo.reload!(source).original_url == @url
  end

  test "a collection response cannot create an individual-video preview", %{conn: conn} do
    media_profile_fixture()

    expect(YtDlpRunnerMock, :run, fn _, :inspect_url, opts, template, runner_opts ->
      assert {:playlist_items, 0} in opts
      assert List.keyfind(opts, :print_to_file, 0) == {:print_to_file, "playlist:" <> template}
      assert runner_opts[:output_filepath] in opts

      {:ok,
       Jason.encode!(%{
         _type: "playlist",
         id: "collection",
         title: "Collection with full entries",
         extractor_key: "PeerTubePlaylist",
         upload_date: "20261201",
         formats: [%{format_id: "mp4"}],
         entries: [%{id: "123", title: "An entry with full metadata", formats: [%{format_id: "mp4"}]}]
       })}
    end)

    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    view |> form("#other-sites-form", %{url: @url}) |> render_submit()
    assert render_async(view) =~ "accounts, channels and playlists are not supported"
    refute has_element?(view, "#other-sites-download")
  end

  test "changing the URL after fetching removes the preview", %{conn: conn} do
    media_profile_fixture()

    expect(YtDlpRunnerMock, :run, fn _, :inspect_url, _, _, _ ->
      {:ok,
       Jason.encode!(%{
         id: "123",
         title: "Fetched title",
         extractor_key: "PeerTube",
         formats: [%{}],
         upload_date: "20261201"
       })}
    end)

    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    view |> form("#other-sites-form", %{url: @url}) |> render_submit()
    assert render_async(view) =~ "Fetched title"
    view |> form("#other-sites-form", %{url: "https://peertube.tv/w/different"}) |> render_change()
    refute has_element?(view, "#other-sites-preview")
    render_click(view, "download")
    assert Repo.aggregate(Source, :count) == 0
  end

  test "migration review refuses intake without writing a source" do
    profile = media_profile_fixture()
    previous = Application.get_env(:pinchflat, :postgres_migration_boot_held)
    Application.put_env(:pinchflat, :postgres_migration_boot_held, true)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:pinchflat, :postgres_migration_boot_held),
        else: Application.put_env(:pinchflat, :postgres_migration_boot_held, previous)
    end)

    preview = %{id: "123", site: "PeerTube", url: @url, title: "Example", downloadable?: true}
    assert {:error, :migration_hold_active} = OtherSites.download(preview, profile.id)
    assert Repo.aggregate(Source, :count) == 0
  end

  test "the default profile is preselected and the old cookies toggle is gone", %{conn: conn} do
    media_profile_fixture()
    default = media_profile_fixture()
    assert {:ok, _} = Pinchflat.Profiles.set_default_media_profile(default.id)

    expect(YtDlpRunnerMock, :run, fn _, :inspect_url, _, _, opts ->
      assert opts[:use_cookies] == false
      refute Keyword.has_key?(opts, :cookies_filepath)
      {:ok, Jason.encode!(%{id: "123", extractor_key: "PeerTube", formats: [%{}], upload_date: "20261201"})}
    end)

    {:ok, view, html} = live_isolated(conn, OtherSitesLive)
    assert has_element?(view, "#other-sites-profile[value='#{default.id}']")
    refute has_element?(view, "#other-sites-cookies")
    refute html =~ "Use uploaded cookies"
    refute has_element?(view, "#other-sites-site-cookies")
    refute has_element?(view, "#other-sites-saved-cookies")
    assert html =~ "https://github.com/kieraneglin/pinchflat/wiki/Cookies"
    assert html =~ "Settings"
    assert html =~ "login sessions"
    assert html =~ "videos added earlier without cookies stay without them"

    view |> form("#other-sites-form", %{url: @url}) |> render_submit()
    assert render_async(view) =~ "123"
    assert has_element?(view, "#other-sites-site-cookies")
    assert render(view) =~ "No cookies for peertube.tv"
  end

  test "missing publication dates cannot queue downloads", %{conn: conn} do
    media_profile_fixture()

    expect(YtDlpRunnerMock, :run, fn _, :inspect_url, _, _, _ ->
      {:ok, Jason.encode!(%{id: "123", extractor_key: "PeerTube", formats: [%{}]})}
    end)

    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    view |> form("#other-sites-form", %{url: @url}) |> render_submit()
    assert render_async(view) =~ "without a publication date"
    assert has_element?(view, "#other-sites-download[disabled]")
    render_click(view, "download")
    assert Repo.aggregate(Source, :count) == 0
  end

  test "another site's media IDs do not appear as YouTube library copies" do
    profile = media_profile_fixture()
    video_id = "dQw4w9WgXcQ"
    preview = %{id: video_id, site: "PeerTube", url: @url, title: "Example", downloadable?: true}
    assert {:ok, source} = OtherSites.download(preview, profile.id)
    media_item_fixture(%{source_id: source.id, media_id: video_id})
    status = Pinchflat.YoutubeBrowser.Status.enrich_videos([video_id], selected_profile_id: profile.id)[video_id]
    assert status.copies == []
    assert {:ok, :indexing} = Pinchflat.YoutubeBrowser.Intake.download_video(video_id, profile.id)
    assert Repo.aggregate(Source, :count) == 2
  end

  test "empty state renders initially and profile select drives download", %{conn: conn} do
    first = media_profile_fixture(%{name: "First profile"})
    second = media_profile_fixture(%{name: "Second profile"})
    assert {:ok, _} = Pinchflat.Profiles.set_default_media_profile(first.id)

    expect(YtDlpRunnerMock, :run, fn @url, :inspect_url, _, _, _ ->
      {:ok,
       Jason.encode!(%{
         id: "123",
         title: "Selected profile video",
         extractor_key: "PeerTube",
         formats: [%{}],
         upload_date: "20261201"
       })}
    end)

    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    assert has_element?(view, "#other-sites-empty")
    assert render(view) =~ "Paste a video link"
    assert render(view) =~ "Pinchflat-ngx shows what yt-dlp finds before anything downloads."

    view |> render_change("change", %{"url" => @url, "profile_id" => to_string(second.id)})
    view |> form("#other-sites-form", %{url: @url}) |> render_submit()
    assert render_async(view) =~ "Selected profile video"
    refute has_element?(view, "#other-sites-empty")

    render_click(view, "download")
    assert has_element?(view, "#other-sites-destination")
    refute has_element?(view, "#other-sites-empty")
    assert Repo.get_by!(Source, media_profile_id: second.id).custom_name == "Selected profile video"
  end

  test "no media profiles state shows Create a media profile link", %{conn: conn} do
    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    assert has_element?(view, "a[href='/media_profiles/new']", "Create a media profile")
  end

  test "downloading without site cookies leaves cookie_site nil", %{conn: conn} do
    profile = media_profile_fixture()

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :inspect_url, _, _, opts ->
      assert opts[:use_cookies] == false
      refute Keyword.has_key?(opts, :cookies_filepath)

      {:ok,
       Jason.encode!(%{
         id: "vimeo-no-cookie",
         title: "Public Vimeo",
         extractor_key: "Vimeo",
         formats: [%{}],
         upload_date: "20261201"
       })}
    end)

    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    view |> form("#other-sites-form", %{url: @vimeo_url}) |> render_submit()
    assert render_async(view) =~ "No cookies for vimeo.com"
    render_click(view, "download")
    source = Repo.get_by!(Source, media_profile_id: profile.id)
    assert is_nil(source.cookie_site)
  end

  test "uploading valid site cookies, fetching with them, replacing, and removing", %{conn: conn} do
    profile = media_profile_fixture()

    # Initial fetch fails (e.g. login required); Cookies for this site appears so the user can upload.
    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :inspect_url, _, _, opts ->
      assert opts[:use_cookies] == false
      refute Keyword.has_key?(opts, :cookies_filepath)
      {:error, "Sign in required", 1}
    end)

    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    view |> form("#other-sites-form", %{url: @vimeo_url}) |> render_submit()
    html = render_async(view)
    assert html =~ "No cookies for vimeo.com"
    assert has_element?(view, "#other-sites-site-cookies")
    refute has_element?(view, "#other-sites-cookie-remove")
    refute has_element?(view, "#other-sites-saved-cookies")

    upload =
      file_input(view, "#site-cookies-form", :site_cookies, [
        %{name: "vimeo.txt", content: @vimeo_cookie, type: "text/plain"}
      ])

    render_upload(upload, "vimeo.txt")
    html = view |> element("#site-cookies-form") |> render_submit()

    assert html =~ "Using cookies for vimeo.com"
    # LiveView drops a consumed upload entry on the next render.
    assert render(view) =~ "Replace"
    assert has_element?(view, "#other-sites-cookie-remove[data-confirm='Remove cookies for vimeo.com?']")
    assert html =~ "Saved cookies for vimeo.com"
    assert has_element?(view, "#other-sites-saved-cookies li[data-site='vimeo.com']")
    assert has_element?(view, "#other-sites-saved-cookies button[data-confirm='Remove cookies for vimeo.com?']")
    refute html =~ "vimeo-live-secret"
    assert SiteCookies.present?("vimeo.com")

    # Fetch details again: uses the site cookie snapshot and never the global file.
    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :inspect_url, _, _, opts ->
      refute opts[:use_cookies]
      snapshot = Keyword.fetch!(opts, :cookies_filepath)
      assert File.read!(snapshot) == @vimeo_cookie
      refute snapshot == CookieFile.filepath()

      {:ok,
       Jason.encode!(%{
         id: "vimeo-gated",
         title: "Gated Vimeo Video",
         extractor_key: "Vimeo",
         formats: [%{}],
         upload_date: "20261201"
       })}
    end)

    view |> form("#other-sites-form", %{url: @vimeo_url}) |> render_submit()
    html = render_async(view)
    assert html =~ "Gated Vimeo Video"
    assert html =~ "Using cookies for vimeo.com"

    # Replace existing site cookies; stale preview clears so user fetches again before downloading.
    replace_upload =
      file_input(view, "#site-cookies-form", :site_cookies, [
        %{name: "vimeo-new.txt", content: @vimeo_cookie_replaced, type: "text/plain"}
      ])

    render_upload(replace_upload, "vimeo-new.txt")
    html = view |> element("#site-cookies-form") |> render_submit()
    assert html =~ "Using cookies for vimeo.com"
    refute has_element?(view, "#other-sites-preview")

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :inspect_url, _, _, opts ->
      refute opts[:use_cookies]
      assert File.read!(Keyword.fetch!(opts, :cookies_filepath)) == @vimeo_cookie_replaced

      {:ok,
       Jason.encode!(%{
         id: "vimeo-gated",
         title: "Gated Vimeo Video",
         extractor_key: "Vimeo",
         formats: [%{}],
         upload_date: "20261201"
       })}
    end)

    view |> form("#other-sites-form", %{url: @vimeo_url}) |> render_submit()
    assert render_async(view) =~ "Gated Vimeo Video"

    render_click(view, "download")
    source = Repo.get_by!(Source, media_profile_id: profile.id)
    assert source.cookie_site == "vimeo.com"
    assert source.cookie_behaviour == :disabled

    # Remove from Cookies for this site.
    html = view |> element("#other-sites-cookie-remove") |> render_click()
    assert html =~ "No cookies for vimeo.com"
    refute has_element?(view, "#other-sites-cookie-remove")
    refute has_element?(view, "#other-sites-saved-cookies")
    refute SiteCookies.present?("vimeo.com")
  end

  test "invalid site cookie uploads show Settings validation messages and preserve valid files", %{conn: conn} do
    assert :ok = SiteCookies.save("vimeo.com", @vimeo_cookie)
    assert :ok = SiteCookies.save("nebula.tv", @vimeo_cookie)

    expect(YtDlpRunnerMock, :run, fn @vimeo_url, :inspect_url, _, _, _ ->
      {:ok,
       Jason.encode!(%{id: "123", title: "Vimeo", extractor_key: "Vimeo", formats: [%{}], upload_date: "20261201"})}
    end)

    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    assert has_element?(view, "#other-sites-saved-cookies li[data-site='nebula.tv']")
    assert has_element?(view, "#other-sites-saved-cookies li[data-site='vimeo.com']")

    view |> form("#other-sites-form", %{url: @vimeo_url}) |> render_submit()
    assert render_async(view) =~ "Using cookies for vimeo.com"

    # Non-Netscape .txt rejected
    invalid_upload =
      file_input(view, "#site-cookies-form", :site_cookies, [
        %{name: "bad.txt", content: "not a netscape cookie file", type: "text/plain"}
      ])

    render_upload(invalid_upload, "bad.txt")
    html = view |> element("#site-cookies-form") |> render_submit()
    assert html =~ "Not a valid Netscape cookies file"
    assert html =~ "Using cookies for vimeo.com"
    {:ok, saved_path} = SiteCookies.path("vimeo.com")
    assert File.read!(saved_path) == @vimeo_cookie

    # Empty .txt rejected
    empty_upload =
      file_input(view, "#site-cookies-form", :site_cookies, [
        %{name: "empty.txt", content: "   ", type: "text/plain"}
      ])

    render_upload(empty_upload, "empty.txt")
    html = view |> element("#site-cookies-form") |> render_submit()
    assert html =~ "File is empty"

    # Wrong extension rejected by LiveView upload config
    wrong_ext =
      file_input(view, "#site-cookies-form", :site_cookies, [
        %{name: "cookies.json", content: @vimeo_cookie, type: "application/json"}
      ])

    assert {:error, [[_, :not_accepted]]} = render_upload(wrong_ext, "cookies.json")
    assert render(view) =~ "Only .txt files are accepted"

    # Removing another site from Saved site cookies leaves vimeo.com intact
    html =
      view
      |> element("#other-sites-saved-cookies li[data-site='nebula.tv'] button")
      |> render_click()

    refute has_element?(view, "#other-sites-saved-cookies li[data-site='nebula.tv']")
    assert has_element?(view, "#other-sites-saved-cookies li[data-site='vimeo.com']")
    assert html =~ "Using cookies for vimeo.com"
    refute SiteCookies.present?("nebula.tv")
  end
end
