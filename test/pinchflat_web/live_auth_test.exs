defmodule PinchflatWeb.LiveAuthTest do
  use PinchflatWeb.ConnCase

  import Phoenix.LiveViewTest

  alias PinchflatWeb.Browse.BrowseLive

  setup do
    old_oidc = Application.get_env(:pinchflat, :oidc)
    on_exit(fn -> Application.put_env(:pinchflat, :oidc, old_oidc) end)
    Application.put_env(:pinchflat, :oidc, issuer: "https://sso.test")
  end

  test "redirects a LiveView mount without an SSO session to login", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/auth/login"}}} = live_isolated(conn, BrowseLive)
  end

  test "mounts a LiveView with an SSO session", %{conn: conn} do
    conn = init_test_session(conn, %{sso_user: %{"sub" => "user"}})

    assert {:ok, _view, _html} = live_isolated(conn, BrowseLive)
  end

  test "rejects an expired remembered session at LiveView mount", %{conn: conn} do
    conn =
      init_test_session(conn, %{
        sso_user: %{"sub" => "user"},
        sso_remember_until: System.system_time(:second) - 1
      })

    assert {:error, {:redirect, %{to: "/auth/login"}}} = live_isolated(conn, BrowseLive)
  end

  test "redirects a connected LiveView when its remembered session expires", %{conn: conn} do
    conn =
      init_test_session(conn, %{
        sso_user: %{"sub" => "user"},
        sso_remember_until: System.system_time(:second) + 60
      })

    assert {:ok, view, _html} = live_isolated(conn, BrowseLive)
    send(view.pid, :sso_session_expired)
    assert_redirect(view, "/auth/login")
  end

  test "protects the settings-changing upgrade component", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/auth/login"}}} = live_isolated(conn, Pinchflat.UpgradeButtonLive)
    refute Pinchflat.Settings.get!(:pro_enabled)
  end

  test "login renders without protected LiveViews", %{conn: conn} do
    conn = get(conn, "/auth/login")
    html = html_response(conn, 200)
    assert html =~ "Sign in"
    refute html =~ "upgradeForm"
    refute html =~ "data-phx-session"
  end

  test "mounts without a session when OIDC is disabled", %{conn: conn} do
    Application.put_env(:pinchflat, :oidc, nil)

    assert {:ok, _view, _html} = live_isolated(conn, BrowseLive)
  end

  test "rejects a connected dashboard mount without an SSO session", %{conn: conn} do
    Application.put_env(:pinchflat, :oidc, nil)
    conn = get(conn, "/dev/dashboard/home")
    assert html_response(conn, 200)
    Application.put_env(:pinchflat, :oidc, issuer: "https://sso.test")

    assert {:error, {:redirect, %{to: "/auth/login"}}} = live(conn)
  end
end
