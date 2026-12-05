defmodule PinchflatWeb.PwaControllerTest do
  use PinchflatWeb.ConnCase

  describe "manifest" do
    test "is public and declares the share target", %{conn: conn} do
      conn = get(conn, "/manifest.webmanifest")

      assert get_resp_header(conn, "content-type") |> hd() =~ "application/manifest+json"
      manifest = Jason.decode!(response(conn, 200))

      assert manifest["display"] == "standalone"
      assert manifest["start_url"] == "/"
      assert manifest["share_target"]["action"] == "/share"
      assert manifest["share_target"]["method"] == "GET"
      assert manifest["share_target"]["params"] == %{"title" => "title", "text" => "text", "url" => "url"}

      assert for(icon <- manifest["icons"], do: {icon["sizes"], icon["purpose"]}) ==
               [{"192x192", "any"}, {"192x192", "maskable"}]

      for icon <- manifest["icons"] do
        assert File.exists?(Path.join("priv/static", icon["src"]))
      end
    end
  end

  describe "with basic auth enabled" do
    setup do
      Application.put_env(:pinchflat, :basic_auth_username, "user")
      Application.put_env(:pinchflat, :basic_auth_password, "pass")

      on_exit(fn ->
        Application.delete_env(:pinchflat, :basic_auth_username)
        Application.delete_env(:pinchflat, :basic_auth_password)
      end)
    end

    test "the manifest and service worker stay public", %{conn: conn} do
      assert get(conn, "/manifest") |> response(200)
      assert get(build_conn(), "/service_worker.js") |> response(200)
    end

    test "the share route still needs credentials", %{conn: conn} do
      assert get(conn, "/share", %{"text" => "https://youtu.be/dQw4w9WgXcQ"}) |> response(401)
    end
  end

  describe "service worker" do
    test "is served as uncached JavaScript", %{conn: conn} do
      conn = get(conn, "/service_worker.js")

      assert response(conn, 200) =~ "addEventListener('install'"
      assert get_resp_header(conn, "content-type") |> hd() =~ "text/javascript"
      assert get_resp_header(conn, "cache-control") == ["no-cache"]
    end
  end

  describe "share" do
    test "opens the New Source form prefilled like the userscript does", %{conn: conn} do
      conn =
        get(conn, "/share", %{
          "title" => "Building a tiny CPU",
          "text" => "https://youtu.be/dQw4w9WgXcQ?si=AbCdEf123"
        })

      location = redirected_to(conn, 302)
      %URI{path: path, query: query} = URI.parse(location)

      assert path == "/sources/new"

      assert URI.decode_query(query) == %{
               "original_url" => "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
               "source_type" => "video",
               "custom_name" => "Building a tiny CPU",
               "download_members_only_media" => "false"
             }
    end

    # A name and type are shared, so the form doesn't look the channel up with yt-dlp.
    test "the prefilled form shows the shared link and name", %{conn: conn} do
      location =
        conn
        |> get("/share", %{"title" => "Some Channel", "text" => "https://youtube.com/@SomeChannel"})
        |> redirected_to(302)

      html = build_conn() |> get(location) |> html_response(200)

      assert html =~ "https://www.youtube.com/@SomeChannel"
      assert html =~ "Some Channel"
    end

    test "explains when nothing usable was shared", %{conn: conn} do
      conn = get(conn, "/share", %{"title" => "Just some words"})

      assert redirected_to(conn, 302) == "/sources/new"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "didn't include a link"
    end
  end

  test "the root layout links the manifest and service worker", %{conn: conn} do
    html = conn |> get("/sources/new") |> html_response(200)

    assert html =~ ~s(rel="manifest" href="/manifest" crossorigin="use-credentials")
    assert html =~ ~s(data-service-worker="/service_worker")
  end
end
