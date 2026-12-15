defmodule PinchflatWeb.MediaProfileControllerTest do
  use PinchflatWeb.ConnCase

  import Pinchflat.ProfilesFixtures

  alias Pinchflat.Profiles
  alias Pinchflat.Repo
  alias Pinchflat.Settings
  alias Pinchflat.Profiles.MediaProfileDeletionWorker

  @create_attrs %{name: "some name", output_path_template: "output_template.{{ ext }}"}
  @update_attrs %{
    name: "some updated name",
    output_path_template: "new_output_template.{{ ext }}"
  }
  @invalid_attrs %{name: nil, output_path_template: nil}

  setup do
    Settings.set(onboarding: false)

    :ok
  end

  describe "index" do
    test "lists all media_profiles", %{conn: conn} do
      profile = media_profile_fixture()
      conn = get(conn, ~p"/media_profiles")

      assert html_response(conn, 200) =~ "Media Profiles"
      assert html_response(conn, 200) =~ profile.name
    end

    test "omits profiles that have marked_for_deletion_at set", %{conn: conn} do
      profile = media_profile_fixture(marked_for_deletion_at: DateTime.utc_now())
      conn = get(conn, ~p"/media_profiles")
      refute html_response(conn, 200) =~ profile.name
    end
  end

  describe "new media_profile" do
    setup :isolate_extras_directory

    test "renders form", %{conn: conn} do
      conn = get(conn, ~p"/media_profiles/new")
      html = html_response(conn, 200)

      assert html =~ "New Media Profile"
      assert html =~ "Ignore YouTube Super Resolution"
      assert html =~ ~s(name="media_profile[ignore_youtube_super_resolution]")
      assert html =~ ~s(name="media_profile[watch_window_days]")
      assert html =~ "Watch window (days)"
    end

    test "renders section navigation, the settings search and a save bar", %{conn: conn} do
      html = conn |> get(~p"/media_profiles/new") |> html_response(200)

      for id <-
            ~w(profile-preset profile-general profile-subtitles profile-thumbnails profile-metadata
               profile-release-format profile-quality profile-retention profile-media-center profile-sponsorblock
               profile-yt-dlp profile-template-help) do
        assert html =~ ~s(id="#{id}")
        assert html =~ ~s(href="##{id}")
      end

      assert html =~ ~s|x-data="settingsNav()"|
      assert html =~ ~s(id="setting-search")
      refute html =~ ~s(aria-label="Settings in )
      # Save sits under the section rail on lg and in a bar fixed to the card's bottom below lg.
      assert html =~ ~r/lg:border-t[^"]*lg:pt-4">\s*<button[^>]*>\s*Save media profile/
      assert html =~ ~r/data-save-bar[^>]*lg:hidden[^>]*>.*?Save media profile/s
      assert html =~ "lg:bg-theme-surface-2"

      separated =
        Regex.scan(~r/<section\s+id="(profile-[a-z-]+)"[^>]*theme-surface-raised/, html, capture: :all_but_first)

      assert length(separated) == 12
      refute html =~ ~r/<section\s+id="profile-[a-z-]+"[^>]*border-t/
    end

    test "gives settings without a single field a jump target", %{conn: conn} do
      html = conn |> get(~p"/media_profiles/new") |> html_response(200)

      for id <-
            ~w(profile-preset-picker profile-sponsorblock-remove profile-sponsorblock-mark media-profile-yt-dlp-options) do
        assert html =~ ~r/id="#{id}"[^>]*data-setting[\s>]/
      end
    end

    test "shows every setting without an editing mode", %{conn: conn} do
      html = conn |> get(~p"/media_profiles/new") |> html_response(200)

      refute html =~ "advancedMode"
      refute html =~ "Editing Mode"
      assert html =~ ~s(name="media_profile[audio_track]")
      assert html =~ ~s(name="media_profile[media_container]")
      assert html =~ ~r/<summary[^>]*>.*?Custom yt-dlp options.*?No local options.*?<\/summary>/s
      refute html =~ ~r/<details[^>]*\sopen/
    end

    test "renders correct layout when onboarding", %{conn: conn} do
      Settings.set(onboarding: true)
      conn = get(conn, ~p"/media_profiles/new")

      refute html_response(conn, 200) =~ "<span>MENU</span>"
    end
  end

  describe "create media_profile" do
    test "redirects to show when data is valid", %{conn: conn} do
      conn = post(conn, ~p"/media_profiles", media_profile: @create_attrs)

      assert %{id: id} = redirected_params(conn)
      assert redirected_to(conn) == ~p"/media_profiles/#{id}"

      conn = get(conn, ~p"/media_profiles/#{id}")
      assert html_response(conn, 200) =~ "Media Profile"
    end

    test "persists a positive watch window from the form", %{conn: conn} do
      conn = post(conn, ~p"/media_profiles", media_profile: Map.put(@create_attrs, :watch_window_days, 14))

      assert %{id: id} = redirected_params(conn)
      assert Profiles.get_media_profile!(id).watch_window_days == 14
    end

    test "renders errors when data is invalid", %{conn: conn} do
      conn = post(conn, ~p"/media_profiles", media_profile: @invalid_attrs)
      assert html_response(conn, 200) =~ "New Media Profile"
    end

    test "redirects to onboarding when onboarding", %{conn: conn} do
      Settings.set(onboarding: true)
      conn = post(conn, ~p"/media_profiles", media_profile: @create_attrs)

      assert redirected_to(conn) == ~p"/?onboarding=1"
    end

    test "renders correct layout on error when onboarding", %{conn: conn} do
      Settings.set(onboarding: true)
      conn = post(conn, ~p"/media_profiles", media_profile: @invalid_attrs)

      refute html_response(conn, 200) =~ "MENU"
    end

    test "preloads some attributes when using a template", %{conn: conn} do
      profile = media_profile_fixture(name: "My first profile", download_subs: true, sub_langs: "de")

      conn = get(conn, ~p"/media_profiles/new", %{"template_id" => profile.id})
      assert html_response(conn, 200) =~ "New Media Profile"
      assert html_response(conn, 200) =~ profile.sub_langs
      refute html_response(conn, 200) =~ profile.name
    end
  end

  describe "edit media_profile" do
    setup [:create_media_profile]

    test "renders form for editing chosen media_profile", %{
      conn: conn,
      media_profile: media_profile
    } do
      conn = get(conn, ~p"/media_profiles/#{media_profile}/edit")
      assert html_response(conn, 200) =~ "Editing \"#{media_profile.name}\""
    end
  end

  describe "update media_profile" do
    setup [:create_media_profile]

    test "redirects when data is valid", %{conn: conn, media_profile: media_profile} do
      conn = put(conn, ~p"/media_profiles/#{media_profile}", media_profile: @update_attrs)
      assert redirected_to(conn) == ~p"/media_profiles/#{media_profile}"

      conn = get(conn, ~p"/media_profiles/#{media_profile}")
      assert html_response(conn, 200) =~ "some updated name"
    end

    test "persists the YouTube Super Resolution preference", %{conn: conn, media_profile: media_profile} do
      conn =
        put(conn, ~p"/media_profiles/#{media_profile}",
          media_profile: Map.put(@update_attrs, :ignore_youtube_super_resolution, true)
        )

      assert redirected_to(conn) == ~p"/media_profiles/#{media_profile}"
      assert Repo.reload!(media_profile).ignore_youtube_super_resolution
    end

    test "saves accurate SponsorBlock cuts for MP4 video profiles", %{conn: conn, media_profile: media_profile} do
      refute media_profile.sponsorblock_accurate_cuts
      attrs = Map.put(@update_attrs, :sponsorblock_accurate_cuts, "true")

      saved = put(conn, ~p"/media_profiles/#{media_profile}", media_profile: attrs)
      assert redirected_to(saved) == ~p"/media_profiles/#{media_profile}"
      assert Repo.reload!(media_profile).sponsorblock_accurate_cuts

      rejected =
        put(conn, ~p"/media_profiles/#{media_profile}", media_profile: Map.put(attrs, :preferred_resolution, "audio"))

      assert html_response(rejected, 200) =~ "requires an MP4 video profile"
      assert Repo.reload!(media_profile).preferred_resolution == media_profile.preferred_resolution
    end

    test "persists and clears profile codec preferences", %{conn: conn, media_profile: media_profile} do
      put(conn, ~p"/media_profiles/#{media_profile}",
        media_profile: Map.merge(@update_attrs, %{video_codec_preference: "vp9,avc", audio_codec_preference: "opus"})
      )

      media_profile = Repo.reload!(media_profile)
      assert {media_profile.video_codec_preference, media_profile.audio_codec_preference} == {"vp9,avc", "opus"}

      conn = get(conn, ~p"/media_profiles/#{media_profile}/edit")
      assert html_response(conn, 200) =~ "Set codec preferences for this profile"

      put(conn, ~p"/media_profiles/#{media_profile}",
        media_profile: Map.merge(@update_attrs, %{video_codec_preference: "", audio_codec_preference: ""})
      )

      media_profile = Repo.reload!(media_profile)
      assert {media_profile.video_codec_preference, media_profile.audio_codec_preference} == {nil, nil}
    end

    test "renders errors when data is invalid", %{conn: conn, media_profile: media_profile} do
      conn = put(conn, ~p"/media_profiles/#{media_profile}", media_profile: @invalid_attrs)
      assert html_response(conn, 200) =~ "Editing \"#{media_profile.name}\""
    end

    test "marks a staged reconcile plan stale", %{conn: conn, media_profile: media_profile} do
      {:ok, plan} = Pinchflat.Reconciliation.create_plan(%{mode: :local, status: :ready})

      put(conn, ~p"/media_profiles/#{media_profile}", media_profile: @update_attrs)

      assert Pinchflat.Reconciliation.get_plan!(plan.id).status == :stale
    end
  end

  describe "delete media_profile in all cases" do
    setup [:create_media_profile]

    test "redirects to the media_profiles page", %{conn: conn, media_profile: media_profile} do
      conn = delete(conn, ~p"/media_profiles/#{media_profile}")

      assert redirected_to(conn) == ~p"/media_profiles"
    end

    test "sets marked_for_deletion_at", %{conn: conn, media_profile: media_profile} do
      delete(conn, ~p"/media_profiles/#{media_profile}")
      assert Repo.reload!(media_profile).marked_for_deletion_at
    end
  end

  describe "delete media_profile when just deleting the records" do
    setup [:create_media_profile]

    test "enqueues a job without the delete_files arg", %{conn: conn, media_profile: media_profile} do
      delete(conn, ~p"/media_profiles/#{media_profile}")

      assert [%{args: %{"delete_files" => false}}] = all_enqueued(worker: MediaProfileDeletionWorker)
    end
  end

  describe "delete media_profile when deleting the records and files" do
    setup [:create_media_profile]

    setup do
      stub(UserScriptRunnerMock, :run, fn _event_type, _data -> {:ok, "", 0} end)

      :ok
    end

    test "enqueues a job with the delete_files arg", %{conn: conn, media_profile: media_profile} do
      delete(conn, ~p"/media_profiles/#{media_profile}?delete_files=true")

      assert [%{args: %{"delete_files" => true}}] = all_enqueued(worker: MediaProfileDeletionWorker)
    end
  end

  describe "default media profile actions" do
    test "sets an existing profile as default and renders the indicator", %{conn: conn} do
      first = media_profile_fixture(%{name: "First Profile"})
      second = media_profile_fixture(%{name: "Second Profile"})

      conn = post(conn, ~p"/media_profiles/#{second}/set_default")
      assert redirected_to(conn) == ~p"/media_profiles"
      assert Profiles.default_media_profile_id() == second.id

      assert Phoenix.Flash.get(conn.assigns.flash, :default_profile_saved)
      refute Phoenix.Flash.get(conn.assigns.flash, :info)

      html = conn |> recycle() |> get(~p"/media_profiles") |> html_response(200)
      assert html =~ ~s(id="default-profile-saved-toast")
      assert html =~ "is now the default media profile."
      {first_position, _} = :binary.match(html, ~s(href="/media_profiles/#{first.id}"))
      {second_position, _} = :binary.match(html, ~s(href="/media_profiles/#{second.id}"))
      assert first_position < second_position
      assert html =~ "Default"
      assert html =~ ~s(/media_profiles/#{first.id}/set_default)
      refute html =~ ~s(/media_profiles/#{second.id}/set_default)
      assert html =~ ~r/<button[^>]*disabled[^>]*>\s*<span[^>]*hero-check[^>]*><\/span>\s*Current default/
    end

    test "rejects setting an unavailable or deletion-pending profile as default", %{conn: conn} do
      profile = media_profile_fixture(%{name: "Deleting Profile"})
      {:ok, _} = Profiles.update_media_profile(profile, %{marked_for_deletion_at: DateTime.utc_now()})

      conn = post(conn, ~p"/media_profiles/#{profile}/set_default")
      assert redirected_to(conn) == ~p"/media_profiles"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "no longer available"
      assert is_nil(Profiles.default_media_profile_id())

      conn = post(conn, ~p"/media_profiles/999999/set_default")
      assert redirected_to(conn) == ~p"/media_profiles"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "no longer available"
    end

    test "creates a profile with make_default checked and preserves checkbox on error", %{conn: conn} do
      error_html =
        conn
        |> post(~p"/media_profiles", media_profile: @invalid_attrs, make_default: "true")
        |> html_response(200)

      assert error_html =~ ~r/id="make_default"[^>]*checked/

      conn =
        conn
        |> recycle()
        |> post(~p"/media_profiles", media_profile: @create_attrs, make_default: "true")

      assert %{id: id} = redirected_params(conn)
      assert Profiles.default_media_profile_id() == String.to_integer(id)
    end

    test "renders the specific error near the checkbox when setting default fails on create", %{conn: conn} do
      Repo.update_all(Pinchflat.Settings.Setting, set: [plex_enabled: true])

      try do
        html =
          conn
          |> post(~p"/media_profiles", media_profile: @create_attrs, make_default: "true")
          |> html_response(200)

        assert html =~ ~r/id="make_default"[^>]*checked/
        assert html =~ "could not set as default media profile"
      after
        Repo.update_all(Pinchflat.Settings.Setting, set: [plex_enabled: false])
      end
    end
  end

  describe "quality check delay" do
    setup [:create_media_profile]

    test "edit page renders both help texts and search keywords", %{conn: conn, media_profile: media_profile} do
      html = conn |> get(~p"/media_profiles/#{media_profile}/edit") |> html_response(200)

      assert html =~ "Check for a better version after (minutes)"
      assert html =~ ~s(name="media_profile[quality_check_delay_minutes]")
      assert html =~ ~s(max="2880")
      assert html =~ ~s(data-setting-keywords="quality upgrade better version 4k processing")
      assert html =~ "Use it to refresh SponsorBlock segments."
      assert html =~ "Checks run every 10 minutes. 30 to 60 minutes covers most videos"
      assert html =~ "Only videos downloaded within two days of publication are checked"
    end

    test "saves and clears quality_check_delay_minutes", %{conn: conn, media_profile: media_profile} do
      conn =
        put(conn, ~p"/media_profiles/#{media_profile}", media_profile: %{quality_check_delay_minutes: "40"})

      assert redirected_to(conn) == ~p"/media_profiles/#{media_profile}"
      assert Profiles.get_media_profile!(media_profile.id).quality_check_delay_minutes == 40

      conn =
        conn
        |> recycle()
        |> put(~p"/media_profiles/#{media_profile}",
          media_profile: %{quality_check_delay_minutes: ""}
        )

      assert redirected_to(conn) == ~p"/media_profiles/#{media_profile}"
      assert is_nil(Profiles.get_media_profile!(media_profile.id).quality_check_delay_minutes)
    end
  end

  defp create_media_profile(_) do
    media_profile = media_profile_fixture()

    %{media_profile: media_profile}
  end
end
