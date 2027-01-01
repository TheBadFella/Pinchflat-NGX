defmodule PinchflatWeb.LiveAuth do
  @moduledoc """
  Requires an SSO session for LiveView mounts when OIDC is enabled.

  The `/live` socket is mounted in the endpoint, outside the router pipelines,
  so `require_sso_auth/2` never sees socket connections.
  """

  import Phoenix.LiveView

  alias PinchflatWeb.OIDC

  def on_mount(:default, _params, session, socket) do
    if OIDC.enabled?() do
      user = session[to_string(OIDC.session_key())]
      deadline = session["sso_remember_until"]

      if OIDC.session_user(user, deadline) do
        {:cont, expire_remembered_socket(socket, deadline)}
      else
        {:halt, redirect(socket, to: "/auth/login")}
      end
    else
      {:cont, socket}
    end
  end

  defp expire_remembered_socket(socket, nil), do: socket

  defp expire_remembered_socket(socket, deadline) do
    if connected?(socket) do
      remaining = max(0, deadline - System.system_time(:second))
      Process.send_after(self(), :sso_session_expired, :timer.seconds(remaining))

      attach_hook(socket, :sso_session_expiration, :handle_info, fn
        :sso_session_expired, socket -> {:halt, redirect(socket, to: "/auth/login")}
        _message, socket -> {:cont, socket}
      end)
    else
      socket
    end
  end
end
