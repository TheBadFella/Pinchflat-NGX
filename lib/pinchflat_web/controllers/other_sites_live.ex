defmodule PinchflatWeb.OtherSitesLive do
  @moduledoc false
  use PinchflatWeb, :live_view
  on_mount PinchflatWeb.Plugs.PostgresMigrationGate

  alias Pinchflat.OtherSites
  alias Pinchflat.Profiles

  @impl true
  def mount(_params, _session, socket) do
    profiles = Profiles.list_media_profiles() |> Enum.reject(& &1.marked_for_deletion_at)

    profile_id =
      Profiles.default_media_profile_id(profiles) ||
        case profiles do
          [profile] -> profile.id
          _ -> nil
        end

    {:ok,
     assign(socket,
       profiles: profiles,
       profile_id: profile_id,
       url: "",
       use_cookies: false,
       preview: nil,
       loading?: false,
       error: nil,
       destination: nil
     )}
  end

  @impl true
  def handle_event("change", params, socket) do
    url = Map.get(params, "url", socket.assigns.url)
    use_cookies = params["use_cookies"] == "true"
    changed? = url != socket.assigns.url or use_cookies != socket.assigns.use_cookies
    socket = if changed?, do: cancel_async(socket, :inspect), else: socket

    {:noreply,
     assign(socket,
       url: String.slice(url, 0, 2049),
       use_cookies: use_cookies,
       profile_id: profile_id(params["profile_id"], socket.assigns.profiles),
       preview: if(changed?, do: nil, else: socket.assigns.preview),
       destination: nil,
       error: nil,
       loading?: if(changed?, do: false, else: socket.assigns.loading?)
     )}
  end

  def handle_event("fetch", params, socket) do
    url = Map.get(params, "url", socket.assigns.url)
    cookies = params["use_cookies"] == "true"

    socket =
      socket
      |> cancel_async(:inspect)
      |> assign(
        url: url,
        use_cookies: cookies,
        preview: nil,
        error: nil,
        destination: nil,
        profile_id: profile_id(params["profile_id"], socket.assigns.profiles)
      )

    case OtherSites.validate_url(url) do
      {:ok, url} ->
        {:noreply,
         socket |> assign(:loading?, true) |> start_async(:inspect, fn -> OtherSites.inspect_url(url, cookies) end)}

      {:error, reason} ->
        {:noreply, assign(socket, loading?: false, error: error_message(reason))}
    end
  end

  def handle_event("download", _params, %{assigns: %{preview: nil}} = socket), do: {:noreply, socket}

  def handle_event("download", _params, socket) do
    if is_nil(socket.assigns.profile_id) do
      {:noreply, assign(socket, :error, "Choose a media profile before downloading.")}
    else
      case OtherSites.download(socket.assigns.preview, socket.assigns.profile_id, socket.assigns.use_cookies) do
        {:ok, source} ->
          {:noreply, assign(socket, preview: nil, destination: source, error: nil)}

        {:error, {:already_added, source}} ->
          {:noreply,
           assign(socket,
             preview: nil,
             destination: source,
             error: "This video is already added with this profile. Open its source to check progress or retry."
           )}

        {:error, reason} ->
          {:noreply, assign(socket, :error, error_message(reason))}
      end
    end
  end

  @impl true
  def handle_async(:inspect, {:ok, {:ok, preview}}, socket),
    do: {:noreply, assign(socket, loading?: false, preview: preview)}

  def handle_async(:inspect, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, loading?: false, error: error_message(reason))}

  def handle_async(:inspect, {:exit, _}, socket),
    do: {:noreply, assign(socket, loading?: false, error: error_message(:fetch_failed))}

  defp profile_id(value, profiles) do
    case Enum.find(profiles, &(to_string(&1.id) == value)) do
      nil ->
        case profiles do
          [profile] when value in [nil, ""] -> profile.id
          _ -> nil
        end

      profile ->
        profile.id
    end
  end

  defp error_message(:invalid_url), do: "Enter a complete HTTP or HTTPS video URL."

  defp error_message(:credentials_in_url),
    do: "Remove credentials from the URL. Use uploaded cookies for sites that require a login."

  defp error_message(:url_too_long), do: "The URL must be at most 2,048 bytes."

  defp error_message(:youtube_url),
    do: "For YouTube links, use Quick Download on Sources or Paste URL in Browse YouTube."

  defp error_message(:collection_url),
    do:
      "This URL did not return a playable individual video. Paste a video link; accounts, channels and playlists are not supported here yet."

  defp error_message(:missing_date),
    do:
      "This site did not provide a publication date. Downloading videos without a publication date is not supported yet."

  defp error_message(:migration_hold_active),
    do: "Downloads are unavailable during database migration review or transfer."

  defp error_message(:invalid_profile), do: "Choose an available media profile."

  defp error_message(_),
    do:
      "Could not fetch or queue this video. Check the URL and logs. The site may require cookies or may not work with this version of yt-dlp."
end
