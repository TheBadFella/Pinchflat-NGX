defmodule PinchflatWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :pinchflat

  @doc """
  Like `broadcast/3`, but a no-op while the endpoint isn't running yet.

  Oban starts (and runs jobs) before the Endpoint during boot. A plain
  `broadcast/3` raises `ArgumentError` at that point, which fails the job and
  makes `:telemetry` permanently detach the job-state handler.

  Returns :ok | {:error, term()}
  """
  def broadcast_if_running(topic, event, payload) do
    broadcast(topic, event, payload)
  rescue
    ArgumentError -> :ok
  end

  # The session is stored in the cookie, signed and encrypted. The signature
  # prevents tampering; the encryption keeps the contents (SSO user claims,
  # OAuth state/nonce) unreadable to other local users of the browser profile.
  @session_options [
    store: :cookie,
    key: "_pinchflat_key",
    signing_salt: "3hKEgjXG",
    encryption_salt: "SN3RfawsQuJOEW9V",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  # Register first so validation runs after later response callbacks, including static files.
  plug PinchflatWeb.Plugs.ResponseHeaders

  # Serve at "/" the static files from "priv/static" directory.
  #
  # You should set gzip to true if you are running phx.digest
  # when deploying your static files in production.
  plug Plug.Static,
    at: "/",
    from: :pinchflat,
    gzip: Application.compile_env(:pinchflat, :env) == :prod,
    only: PinchflatWeb.static_paths(),
    # `only:` matches path segments literally, so it rejects the digested
    # filenames (eg: /apple-touch-icon-<hash>.png) that `~p` emits in prod —
    # every such request fell through to the router and 404'd. Prefix-match
    # the digestable top-level files so Plug.Static serves them.
    only_matching: ~w(favicon apple-touch-icon)

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
    plug Phoenix.Ecto.CheckRepoStatus, otp_app: :pinchflat
  end

  plug PromEx.Plug, prom_ex_module: Pinchflat.PromEx

  plug Phoenix.LiveDashboard.RequestLogger,
    param_key: "request_logger",
    cookie_key: "request_logger"

  plug Plug.RequestId

  plug Plug.Telemetry,
    event_prefix: [:phoenix, :endpoint],
    log: {__MODULE__, :log_level, []}

  @parsers_opts Plug.Parsers.init(
                  parsers: [:urlencoded, :multipart, :json],
                  pass: ["*/*"],
                  body_reader: {PinchflatWeb.Plugs.RequestBodyReader, :read_body, []},
                  json_decoder: Phoenix.json_library()
                )

  plug :parse_request_body

  defp parse_request_body(conn, _opts) do
    if conn.method == "POST" and PinchflatWeb.Plugs.RequestBodyReader.share_intake_request?(conn) and
         not Enum.any?(get_req_header(conn, "content-type"), &Regex.match?(~r/^application\/json(?:\s*;|$)/i, &1)) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(415, Jason.encode!(%{error: "unsupported_media_type", message: "Use application/json"}))
      |> halt()
    else
      Plug.Parsers.call(conn, @parsers_opts)
    end
  rescue
    Plug.Parsers.RequestTooLargeError ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(413, Jason.encode!(%{error: "payload_too_large", message: "Request body too large"}))
      |> Plug.Conn.halt()
  end

  plug Plug.MethodOverride
  plug :ignore_head_range
  plug Plug.Head
  plug PinchflatWeb.Plugs.ProxyScheme
  plug :session

  plug :override_base_url
  plug :strip_trailing_extension

  plug PinchflatWeb.Router

  # Plug.Head converts HEAD to GET; remove Range before that conversion.
  defp ignore_head_range(%Plug.Conn{method: "HEAD"} = conn, _opts), do: Plug.Conn.delete_req_header(conn, "range")
  defp ignore_head_range(conn, _opts), do: conn

  defp session(conn, _opts) do
    options =
      if Application.get_env(:pinchflat, :force_secure_session_cookie, false),
        do: Keyword.put(@session_options, :secure, true),
        else: @session_options

    conn
    |> Plug.Conn.register_before_send(&persist_remembered_session/1)
    |> Plug.Session.call(Plug.Session.init(options))
  end

  # Plug.Session writes the cookie first. Keep its options and value, and
  # use the original deadline whenever a response needs to write it again.
  defp persist_remembered_session(conn) do
    key = @session_options[:key]

    with %{value: value} = cookie when is_binary(value) <- conn.resp_cookies[key],
         deadline when is_integer(deadline) <- Plug.Conn.get_session(conn, :sso_remember_until) do
      remaining = max(0, deadline - System.system_time(:second))
      cookie = Map.merge(cookie, %{max_age: remaining, secure: true})
      %{conn | resp_cookies: Map.put(conn.resp_cookies, key, cookie)}
    else
      _ -> conn
    end
  end

  # Disables logging in Plug.Telemetry for healthcheck requests
  def log_level(%Plug.Conn{path_info: ["healthcheck"]}), do: false
  def log_level(_), do: :info

  # URLs need to be generated using the host of the current page being accessed
  # for things like Podcast RSS feeds to contain links to the right location.
  #
  # Normally you'd set the `url` option in the Endpoint configuration, but
  # since this is self-hosted and often accessed at multiple different URLs,
  # that would probably be more difficult for end-users to set up than just
  # having the application figure it out.
  defp override_base_url(conn, _opts) do
    new_scheme = conn.private[:router_scheme] || to_string(conn.scheme)

    new_port = if conn.port in [80, 443], do: "", else: ":#{conn.port}"
    new_base_url = "#{new_scheme}://#{conn.host}#{new_port}"

    Phoenix.Controller.put_router_url(conn, new_base_url)
  end

  # Some podcast clients require file extensions, and others still will _add_
  # file extensions to XML files if they don't have them. This plug removes
  # the extension from the path so that the correct route is matched, regardless
  # of the provided extension.
  #
  # This has the downside of in-app generated verified routes not working with
  # extensions so this behaviour may change in the future.
  defp strip_trailing_extension(%{path_info: []} = conn, _opts), do: conn

  defp strip_trailing_extension(conn, _opts) do
    path =
      conn.path_info
      |> List.last()
      |> String.split(".")
      |> Enum.reverse()

    case path do
      [_] ->
        conn

      [_format | fragments] ->
        new_path =
          fragments
          |> Enum.reverse()
          |> Enum.join(".")

        path_fragments = List.replace_at(conn.path_info, -1, new_path)

        %{conn | path_info: path_fragments}
    end
  end
end
