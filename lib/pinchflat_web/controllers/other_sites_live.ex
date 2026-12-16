defmodule PinchflatWeb.OtherSitesLive do
  @moduledoc false
  use PinchflatWeb, :live_view
  on_mount PinchflatWeb.Plugs.PostgresMigrationGate

  alias Pinchflat.OtherSites
  alias Pinchflat.OtherSites.SiteCookies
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
     socket
     |> assign(
       profiles: profiles,
       profile_id: profile_id,
       url: "",
       site: nil,
       site_cookies_present?: false,
       saved_sites: SiteCookies.list(),
       site_cookie_error: nil,
       site_cookie_notice: nil,
       preview: nil,
       loading?: false,
       error: nil,
       destination: nil
     )
     |> allow_upload(:site_cookies,
       accept: ~w(.txt),
       max_entries: 1,
       max_file_size: SiteCookies.max_file_size()
     )}
  end

  @impl true
  def handle_event("change", params, socket) do
    url = Map.get(params, "url", socket.assigns.url)
    changed? = url != socket.assigns.url

    socket =
      if changed? do
        socket
        |> cancel_async(:inspect)
        |> cancel_all_site_cookie_uploads()
      else
        socket
      end

    {:noreply,
     assign(socket,
       url: String.slice(url, 0, 2049),
       profile_id: profile_id(params["profile_id"], socket.assigns.profiles),
       site: if(changed?, do: nil, else: socket.assigns.site),
       site_cookies_present?: if(changed?, do: false, else: socket.assigns.site_cookies_present?),
       site_cookie_error: if(changed?, do: nil, else: socket.assigns.site_cookie_error),
       site_cookie_notice: if(changed?, do: nil, else: socket.assigns.site_cookie_notice),
       preview: if(changed?, do: nil, else: socket.assigns.preview),
       destination: if(changed?, do: nil, else: socket.assigns.destination),
       error: if(changed?, do: nil, else: socket.assigns.error),
       loading?: if(changed?, do: false, else: socket.assigns.loading?)
     )}
  end

  def handle_event("fetch", params, socket) do
    url = Map.get(params, "url", socket.assigns.url)

    socket =
      socket
      |> cancel_async(:inspect)
      |> cancel_all_site_cookie_uploads()
      |> assign(
        url: url,
        preview: nil,
        error: nil,
        destination: nil,
        site: nil,
        site_cookies_present?: false,
        site_cookie_error: nil,
        site_cookie_notice: nil,
        profile_id: profile_id(params["profile_id"], socket.assigns.profiles)
      )

    case OtherSites.validate_url(url) do
      {:ok, validated_url} ->
        site = SiteCookies.site_for_url(validated_url)
        cookie_site = if is_binary(site) and SiteCookies.present?(site), do: site, else: nil

        {:noreply,
         socket
         |> assign(:loading?, true)
         |> start_async(:inspect, fn ->
           {site, OtherSites.inspect_url(validated_url, cookie_site)}
         end)}

      {:error, reason} ->
        {:noreply, assign(socket, loading?: false, error: error_message(reason))}
    end
  end

  def handle_event("validate_site_cookies", _params, socket) do
    {:noreply, assign(socket, site_cookie_error: nil, site_cookie_notice: nil)}
  end

  def handle_event("upload_site_cookies", _params, %{assigns: %{site: nil}} = socket), do: {:noreply, socket}

  def handle_event("upload_site_cookies", _params, %{assigns: %{site: site}} = socket) do
    results =
      consume_uploaded_entries(socket, :site_cookies, fn %{path: path}, _entry ->
        {:ok, SiteCookies.save_from_path(site, path)}
      end)

    case results do
      [:ok] ->
        {:noreply,
         assign(socket,
           site_cookies_present?: SiteCookies.present?(site),
           saved_sites: SiteCookies.list(),
           preview: nil,
           error: nil,
           destination: nil,
           site_cookie_error: nil,
           site_cookie_notice: "Saved cookies for #{site}. Fetch details again to inspect and download with them."
         )}

      [{:error, reason}] ->
        {:noreply,
         assign(socket,
           site_cookies_present?: SiteCookies.present?(site),
           saved_sites: SiteCookies.list(),
           site_cookie_error: site_cookie_error_message(reason),
           site_cookie_notice: nil
         )}

      [] ->
        {:noreply, socket}
    end
  end

  def handle_event("remove_site_cookies", %{"site" => target_site}, socket) do
    case SiteCookies.delete(target_site) do
      :ok ->
        current_site? = target_site == socket.assigns.site
        had_preview? = current_site? and not is_nil(socket.assigns.preview)

        notice =
          cond do
            had_preview? ->
              "Removed cookies for #{target_site}. Fetch details again to inspect without them."

            current_site? ->
              "Removed cookies for #{target_site}."

            true ->
              nil
          end

        {:noreply,
         assign(socket,
           saved_sites: SiteCookies.list(),
           site_cookies_present?: if(current_site?, do: false, else: socket.assigns.site_cookies_present?),
           preview: if(current_site?, do: nil, else: socket.assigns.preview),
           site_cookie_error: if(current_site?, do: nil, else: socket.assigns.site_cookie_error),
           site_cookie_notice: if(current_site?, do: notice, else: socket.assigns.site_cookie_notice)
         )}

      {:error, _reason} ->
        {:noreply, assign(socket, site_cookie_error: "Could not remove cookies for #{target_site}.")}
    end
  end

  def handle_event("download", _params, %{assigns: %{preview: nil}} = socket), do: {:noreply, socket}

  def handle_event("download", _params, socket) do
    if is_nil(socket.assigns.profile_id) do
      {:noreply, assign(socket, :error, "Choose a media profile before downloading.")}
    else
      site = SiteCookies.site_for_url(socket.assigns.preview.url)
      cookie_site = if is_binary(site) and SiteCookies.present?(site), do: site, else: nil

      case OtherSites.download(socket.assigns.preview, socket.assigns.profile_id, cookie_site) do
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
  def handle_async(:inspect, {:ok, {site, {:ok, preview}}}, socket) do
    {:noreply,
     assign(socket,
       loading?: false,
       preview: preview,
       site: site,
       site_cookies_present?: is_binary(site) and SiteCookies.present?(site),
       saved_sites: SiteCookies.list()
     )}
  end

  def handle_async(:inspect, {:ok, {site, {:error, reason}}}, socket) do
    {:noreply,
     assign(socket,
       loading?: false,
       error: error_message(reason),
       site: site,
       site_cookies_present?: is_binary(site) and SiteCookies.present?(site),
       saved_sites: SiteCookies.list()
     )}
  end

  def handle_async(:inspect, {:exit, _}, socket) do
    site = SiteCookies.site_for_url(socket.assigns.url)

    {:noreply,
     assign(socket,
       loading?: false,
       error: error_message(:fetch_failed),
       site: site,
       site_cookies_present?: is_binary(site) and SiteCookies.present?(site),
       saved_sites: SiteCookies.list()
     )}
  end

  defp cancel_all_site_cookie_uploads(socket) do
    Enum.reduce(socket.assigns.uploads.site_cookies.entries, socket, fn entry, acc ->
      cancel_upload(acc, :site_cookies, entry.ref)
    end)
  end

  defp site_cookie_upload_label([], true), do: "Replace"
  defp site_cookie_upload_label([], false), do: "Choose cookies.txt"
  defp site_cookie_upload_label([entry | _], _), do: entry.client_name

  defp valid_site_cookie_upload?(upload) do
    upload.entries != [] and Enum.all?(upload.entries, & &1.valid?)
  end

  defp all_upload_errors(upload) do
    top = upload_errors(upload)
    entry_errs = Enum.flat_map(upload.entries, &upload_errors(upload, &1))
    Enum.uniq(top ++ entry_errs)
  end

  defp error_to_string(:too_large), do: "File is too large (max 5MB)"
  defp error_to_string(:not_accepted), do: "Only .txt files are accepted"
  defp error_to_string(:too_many_files), do: "Only one file can be uploaded"
  defp error_to_string(_), do: "Invalid file"

  defp site_cookie_error_message(:empty), do: "File is empty"
  defp site_cookie_error_message(:invalid), do: "Not a valid Netscape cookies file"
  defp site_cookie_error_message(:too_large), do: "File is too large (max 5MB)"
  defp site_cookie_error_message(:invalid_site), do: "Invalid site"
  defp site_cookie_error_message(_), do: "Could not save cookies file"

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
