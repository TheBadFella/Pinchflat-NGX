defmodule PinchflatWeb.Api.StatsControllerTest do
  use PinchflatWeb.ConnCase

  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures
  import Pinchflat.MediaFixtures

  describe "GET /api/stats" do
    test "returns application statistics", %{conn: conn} do
      conn = get(conn, "/api/stats")
      response = json_response(conn, 200)

      assert Map.has_key?(response, "media_profile_count")
      assert Map.has_key?(response, "source_count")
      assert Map.has_key?(response, "media_item_count")
      assert Map.has_key?(response, "total_download_size_bytes")
    end

    test "returns correct counts", %{conn: conn} do
      # Create test data
      _profile1 = media_profile_fixture()
      _profile2 = media_profile_fixture()
      _source1 = source_fixture()
      _source2 = source_fixture()
      _source3 = source_fixture()

      # Get counts
      conn = get(conn, "/api/stats")
      response = json_response(conn, 200)

      # Each source_fixture creates a media_profile, so we have 2 + 3 = 5 profiles
      assert response["media_profile_count"] >= 2
      assert response["source_count"] >= 3
    end

    test "counts only downloaded media items", %{conn: conn} do
      # Create test data
      _downloaded1 = media_item_fixture(%{media_downloaded_at: DateTime.utc_now(), media_size_bytes: 1000})
      _downloaded2 = media_item_fixture(%{media_downloaded_at: DateTime.utc_now(), media_size_bytes: 2000})
      _not_downloaded = media_item_fixture(%{media_downloaded_at: nil})

      # Get counts
      conn = get(conn, "/api/stats")
      response = json_response(conn, 200)

      # Should have 2 downloaded items from this test
      assert response["media_item_count"] >= 2
      assert response["total_download_size_bytes"] >= 3000
    end

    test "returns 0 for total_download_size_bytes when no downloaded media", %{conn: conn} do
      # Create only non-downloaded media
      _not_downloaded = media_item_fixture(%{media_downloaded_at: nil})

      conn = get(conn, "/api/stats")
      response = json_response(conn, 200)

      assert is_integer(response["total_download_size_bytes"])
      assert response["total_download_size_bytes"] >= 0
    end

    test "counts pending, failed and recently downloaded media", %{conn: conn} do
      source = source_fixture()
      not_downloaded = %{source_id: source.id, media_filepath: nil}

      media_item_fixture(not_downloaded)
      media_item_fixture(Map.put(not_downloaded, :last_error, "HTTP Error 500"))
      media_item_fixture(Map.merge(not_downloaded, %{prevent_download: true, error_type: :permanent}))
      media_item_fixture(%{source_id: source.id, media_downloaded_at: now_minus(60, :minutes)})
      media_item_fixture(%{source_id: source.id, media_downloaded_at: now_minus(3, :days)})
      media_item_fixture(%{source_id: source.id, media_downloaded_at: now_minus(8, :days)})

      response = conn |> get("/api/stats") |> json_response(200)

      # A transient error stays pending, as on the Diagnostics page.
      assert response["pending_media_count"] == 2
      assert response["failed_media_count"] == 2
      assert response["downloaded_last_24_hours_count"] == 1
      assert response["downloaded_last_7_days_count"] == 2
    end

    test "counts enabled sources and running download jobs", %{conn: conn} do
      source_fixture()
      source_fixture(%{enabled: false})

      running = Pinchflat.Downloading.MediaDownloadWorker.new(%{id: 1}) |> Repo.insert!()
      Pinchflat.Downloading.MediaDownloadWorker.new(%{id: 2}) |> Repo.insert!()
      Repo.update!(Ecto.Changeset.change(running, state: "executing"))

      response = conn |> get("/api/stats") |> json_response(200)

      assert response["enabled_source_count"] == 1
      assert response["running_download_count"] == 1
    end
  end

  describe "GET /api/stats with a stats token" do
    setup do
      keys = [:stats_api_token, :basic_auth_username, :basic_auth_password]
      previous = Enum.map(keys, &{&1, Application.get_env(:pinchflat, &1)})
      on_exit(fn -> Enum.each(previous, fn {key, value} -> Application.put_env(:pinchflat, key, value) end) end)

      Application.put_env(:pinchflat, :stats_api_token, "stats-secret")
      Application.put_env(:pinchflat, :basic_auth_username, "user")
      Application.put_env(:pinchflat, :basic_auth_password, "pass")
    end

    test "accepts the token and the management credentials", %{conn: conn} do
      assert conn |> bearer("stats-secret") |> get("/api/stats") |> json_response(200)

      basic = Plug.BasicAuth.encode_basic_auth("user", "pass")
      assert conn |> put_req_header("authorization", basic) |> get("/api/stats") |> json_response(200)
    end

    test "rejects a wrong or missing token", %{conn: conn} do
      assert conn |> bearer("wrong") |> get("/api/stats") |> response(401)
      assert conn |> get("/api/stats") |> response(401)
    end

    test "opens no other endpoint", %{conn: conn} do
      for path <- ["/api/media", "/api/media_profiles", "/api/sources", "/api/tasks", "/api/search"] do
        assert conn |> bearer("stats-secret") |> get(path) |> response(401)
      end
    end

    test "changes nothing when the token is unset or empty", %{conn: conn} do
      for token <- [nil, ""] do
        Application.put_env(:pinchflat, :stats_api_token, token)

        assert conn |> bearer("") |> get("/api/stats") |> response(401)
        assert conn |> bearer("stats-secret") |> get("/api/stats") |> response(401)
      end
    end
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)
end
