defmodule PinchflatWeb.OtherSitesLiveTest do
  use PinchflatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Pinchflat.ProfilesFixtures
  import Pinchflat.MediaFixtures

  alias Pinchflat.Sources.Source
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.OtherSites
  alias Pinchflat.SlowIndexing.MediaCollectionIndexingWorker
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias PinchflatWeb.OtherSitesLive

  @url "https://peertube.tv/w/4eH6tFEYkW5yapWKMpLUbS"

  setup :set_mox_global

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

  test "the default profile is preselected and cookies changes clear a preview", %{conn: conn} do
    media_profile_fixture()
    default = media_profile_fixture()
    assert {:ok, _} = Pinchflat.Profiles.set_default_media_profile(default.id)

    expect(YtDlpRunnerMock, :run, fn _, :inspect_url, _, _, opts ->
      assert opts[:use_cookies] == false
      {:ok, Jason.encode!(%{id: "123", extractor_key: "PeerTube", formats: [%{}], upload_date: "20261201"})}
    end)

    {:ok, view, _} = live_isolated(conn, OtherSitesLive)
    assert has_element?(view, "#other-sites-profile[value='#{default.id}']")
    view |> form("#other-sites-form", %{url: @url}) |> render_submit()
    assert render_async(view) =~ "123"
    view |> form("#other-sites-form", %{use_cookies: "true"}) |> render_change()
    refute has_element?(view, "#other-sites-preview")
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
end
