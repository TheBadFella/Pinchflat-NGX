defmodule PinchflatWeb.DiscoveryLive do
  @moduledoc """
  LiveView for channel discovery suggestions.
  """

  use PinchflatWeb, :live_view
  on_mount PinchflatWeb.Plugs.PostgresMigrationGate

  alias Pinchflat.Discovery
  alias Pinchflat.Discovery.Suggestion
  alias Pinchflat.Discovery.Worker

  @page_size 12

  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(
        visible_suggestions: [],
        suggestion_limit: @page_size,
        more_suggestions: false,
        dismissed_suggestions: [],
        discovery_enabled: Settings.get!(:channel_discovery_enabled),
        mentions_enabled: Settings.get!(:channel_discovery_mentions_enabled),
        featured_enabled: Settings.get!(:channel_discovery_featured_enabled),
        scan_busy: false,
        scan_status: :idle,
        scan_origin: nil,
        load_more_known_ids: nil,
        notice: nil
      )
      |> refresh_suggestions()

    if connected?(socket), do: Discovery.subscribe()

    {:ok, assign(socket, :page_title, "Channel Discovery")}
  end

  def handle_event("refresh", _params, socket) do
    {:noreply,
     socket
     |> refresh_suggestions()
     |> assign(notice: "Suggestions refreshed.")}
  end

  def handle_event("load_more", _params, socket) do
    more_saved_suggestions? = socket.assigns.more_suggestions

    socket =
      socket
      |> update(:suggestion_limit, &(&1 + @page_size))
      |> refresh_suggestions()

    if more_saved_suggestions?, do: {:noreply, socket}, else: queue_scan(socket, :load_more)
  end

  def handle_event("scan", _params, %{assigns: %{scan_busy: true}} = socket) do
    {:noreply, assign(socket, scan_status: :busy, notice: "A discovery scan is already queued or running.")}
  end

  def handle_event("scan", _params, socket), do: queue_scan(socket)

  # Accepting only opens New Source. The suggestion leaves the list once the
  # source is saved, so closing the form keeps it available.
  def handle_event("accept", params, socket) do
    case suggestion_from_params(params) do
      %Suggestion{} = suggestion ->
        {:noreply, push_navigate(socket, to: source_new_path(suggestion))}

      nil ->
        {:noreply, assign(socket, notice: "This suggestion is no longer available.")}
    end
  end

  def handle_event("dismiss", params, socket) do
    visible_count = length(socket.assigns.visible_suggestions)

    {:noreply, socket} =
      update_suggestion(socket, params, &Discovery.dismiss_suggestion/1, "Channel blocked from suggestions.")

    if length(socket.assigns.visible_suggestions) < visible_count, do: queue_scan(socket), else: {:noreply, socket}
  end

  def handle_event("restore", params, socket) do
    update_suggestion(socket, params, &Discovery.restore_suggestion/1, "Channel unblocked.")
  end

  def handle_info(%Phoenix.Socket.Broadcast{topic: topic, event: event, payload: payload}, socket) do
    if topic == Discovery.completion_topic() and event == Discovery.completion_event() do
      scan_status = completion_status(payload)
      notice = completion_notice(payload, socket.assigns.scan_origin, socket.assigns.load_more_known_ids, scan_status)

      {:noreply,
       socket
       |> refresh_suggestions()
       |> assign(
         scan_busy: false,
         scan_origin: nil,
         load_more_known_ids: nil,
         scan_status: scan_status,
         notice: notice
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  def render(assigns) do
    ~H"""
    <div id="discovery-page" data-view="channel-discovery">
      <header id="discovery-header" class="mb-6 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div class="min-w-0">
          <h2 class="text-title-md2 font-bold text-theme-on-surface">Channel Discovery</h2>
          <p class="mt-1 max-w-2xl text-sm text-theme-on-surface-muted">
            Find channels from local metadata and your existing subscriptions.
          </p>
        </div>

        <nav class="flex flex-wrap items-center gap-3" role="group" aria-label="Discovery actions">
          <.button
            id="discovery-refresh"
            type="button"
            variant="secondary"
            phx-click="refresh"
            data-action="refresh"
          >
            <.icon name="hero-arrow-path" class="mr-2 h-4 w-4" aria-hidden="true" /> Refresh
          </.button>
          <.button
            id="discovery-scan"
            type="button"
            variant="primary"
            disabled={@scan_busy}
            phx-click="scan"
            data-action="scan"
            data-scan-state={to_string(@scan_status)}
          >
            <.icon name="hero-magnifying-glass" class="mr-2 h-4 w-4" aria-hidden="true" />
            {scan_button_label(@scan_busy, @scan_status)}
          </.button>
        </nav>
      </header>

      <section
        id="discovery-status-panel"
        class="theme-surface-raised mb-6 px-5 py-5 sm:px-7.5"
        aria-labelledby="discovery-status-heading"
        data-discovery-enabled={to_string(@discovery_enabled)}
      >
        <div class="flex flex-wrap items-center justify-between gap-3">
          <h3 id="discovery-status-heading" class="text-lg font-semibold text-theme-on-surface">Discovery status</h3>
          <span
            id="discovery-scan-status"
            class={["text-sm font-medium", scan_status_class(@scan_status)]}
            role="status"
            aria-live="polite"
            data-status={to_string(@scan_status)}
          >
            {scan_status_label(@scan_status)}
          </span>
        </div>

        <p
          :if={@notice}
          id="discovery-status"
          class="mt-2 text-sm text-theme-on-surface-muted"
          role="status"
          aria-live="polite"
        >
          {@notice}
        </p>

        <dl id="discovery-settings" class="mt-5 grid gap-3 sm:grid-cols-3">
          <div class="theme-surface-accent px-4 py-3" data-setting="channel_discovery_enabled">
            <dt class="text-xs font-medium uppercase tracking-wide text-theme-on-surface-muted">Scheduled scans</dt>
            <dd class="mt-2">
              <span class={[
                "inline-flex items-center rounded-full px-3 py-1 text-xs font-medium",
                setting_badge_class(@discovery_enabled)
              ]}>
                {setting_label(@discovery_enabled)}
              </span>
            </dd>
          </div>
          <div class="theme-surface-accent px-4 py-3" data-setting="channel_discovery_mentions_enabled">
            <dt class="text-xs font-medium uppercase tracking-wide text-theme-on-surface-muted">Mention discovery</dt>
            <dd class="mt-2">
              <span class={[
                "inline-flex items-center rounded-full px-3 py-1 text-xs font-medium",
                setting_badge_class(@mentions_enabled)
              ]}>
                {setting_label(@mentions_enabled)}
              </span>
            </dd>
          </div>
          <div class="theme-surface-accent px-4 py-3" data-setting="channel_discovery_featured_enabled">
            <dt class="text-xs font-medium uppercase tracking-wide text-theme-on-surface-muted">Featured discovery</dt>
            <dd class="mt-2">
              <span class={[
                "inline-flex items-center rounded-full px-3 py-1 text-xs font-medium",
                setting_badge_class(@featured_enabled)
              ]}>
                {setting_label(@featured_enabled)}
              </span>
            </dd>
          </div>
        </dl>

        <p class="mt-4 text-sm text-theme-on-surface-muted">
          Scheduled discovery is controlled in <.link
            href={~p"/settings"}
            class="font-medium text-theme-primary hover:underline"
          >Settings</.link>.
          Manual scans remain available when scheduled scans are disabled.
        </p>
      </section>

      <section
        id="discovery-suggestions"
        class="theme-surface-raised mb-6 px-5 py-5 sm:px-7.5"
        aria-labelledby="discovery-suggestions-heading"
      >
        <div class="mb-4 flex flex-wrap items-end justify-between gap-3">
          <div>
            <h3 id="discovery-suggestions-heading" class="text-lg font-semibold text-theme-on-surface">Suggestions</h3>
            <p class="mt-1 text-sm text-theme-on-surface-muted">Review channels before adding them as sources.</p>
          </div>
          <span class="text-sm text-theme-on-surface-muted" data-visible-count={to_string(length(@visible_suggestions))}>
            {length(@visible_suggestions)} visible
          </span>
        </div>

        <div
          :if={@visible_suggestions == []}
          id="discovery-empty"
          class="theme-surface-accent px-5 py-8 text-center"
          role="status"
        >
          <h3 id="discovery-empty-heading" class="text-lg font-semibold text-theme-on-surface">
            No channel suggestions yet
          </h3>
          <p class="mx-auto mt-2 max-w-xl text-sm text-theme-on-surface-muted">
            Run a scan or refresh this list to look for validated channel suggestions.
          </p>
        </div>

        <div
          :if={@visible_suggestions != []}
          id="discovery-suggestion-list"
          class="grid gap-4 md:grid-cols-2 xl:grid-cols-3"
          data-suggestion-count={to_string(length(@visible_suggestions))}
        >
          <article
            :for={suggestion <- @visible_suggestions}
            id={suggestion_dom_id(suggestion)}
            class="theme-surface-accent flex flex-col gap-4 px-5 py-5"
            data-suggestion-id={suggestion_external_id(suggestion)}
            data-suggestion-state="validated"
          >
            <div class="flex min-w-0 items-start gap-3">
              <img
                :if={suggestion_artwork_url(suggestion)}
                src={suggestion_artwork_url(suggestion)}
                alt={"Artwork for #{suggestion_name(suggestion)}"}
                class="h-14 w-14 shrink-0 rounded-m3-sm object-cover"
                loading="lazy"
              />
              <div class="min-w-0">
                <h3 class="break-words text-lg font-semibold text-theme-on-surface">{suggestion_name(suggestion)}</h3>
                <.link
                  href={suggestion.canonical_url}
                  target="_blank"
                  rel="noreferrer"
                  class="mt-1 block break-all text-sm text-theme-primary hover:underline"
                >
                  {suggestion.canonical_url}
                </.link>
              </div>
            </div>

            <div class="flex items-center justify-between gap-3 text-sm">
              <span class="text-theme-on-surface-muted">Discovery score</span>
              <span class="theme-badge-success rounded-full px-3 py-1 font-medium" data-score={to_string(suggestion.score)}>
                {suggestion.score}
              </span>
            </div>

            <dl class="border-t border-theme-outline/50 pt-3 text-sm">
              <dt class="text-xs font-medium uppercase tracking-wide text-theme-on-surface-muted">Evidence</dt>
              <dd class="mt-1 break-words text-theme-on-surface">{suggestion.evidence}</dd>
            </dl>

            <div class="mt-auto flex flex-wrap gap-2 border-t border-theme-outline/60 pt-4">
              <.button
                id={"accept-suggestion-#{suggestion_external_id(suggestion)}"}
                type="button"
                variant="primary"
                phx-click="accept"
                phx-value-external_channel_id={suggestion_external_id(suggestion)}
                data-action="accept"
                aria-label={"Accept #{suggestion_name(suggestion)}"}
              >
                Accept
              </.button>
              <.button
                id={"dismiss-suggestion-#{suggestion_external_id(suggestion)}"}
                type="button"
                variant="secondary"
                phx-click="dismiss"
                phx-value-external_channel_id={suggestion_external_id(suggestion)}
                data-action="dismiss"
                aria-label={"Block #{suggestion_name(suggestion)}"}
              >
                Block
              </.button>
            </div>
          </article>
        </div>

        <.button
          :if={@visible_suggestions != []}
          id="discovery-load-more"
          type="button"
          variant="secondary"
          phx-click="load_more"
          disabled={@scan_busy && !@more_suggestions}
          class="mt-4"
          aria-controls="discovery-suggestion-list"
        >
          Load more
        </.button>
      </section>

      <section
        id="discovery-dismissed"
        class="theme-surface-raised px-5 py-5 sm:px-7.5"
        aria-labelledby="discovery-dismissed-heading"
      >
        <div class="flex flex-wrap items-end justify-between gap-3">
          <div>
            <h3 id="discovery-dismissed-heading" class="text-lg font-semibold text-theme-on-surface">
              Blocked channels
            </h3>
            <p class="mt-1 text-sm text-theme-on-surface-muted">
              Blocked channels stay out of Discovery until you unblock them.
            </p>
          </div>
          <span class="text-sm text-theme-on-surface-muted" data-dismissed-count={to_string(length(@dismissed_suggestions))}>
            {length(@dismissed_suggestions)} blocked
          </span>
        </div>

        <p
          :if={@dismissed_suggestions == []}
          id="discovery-dismissed-empty"
          class="theme-surface-accent mt-4 px-5 py-4 text-sm text-theme-on-surface-muted"
          role="status"
        >
          No blocked channels.
        </p>

        <ul :if={@dismissed_suggestions != []} id="discovery-dismissed-list" class="mt-4 space-y-3">
          <li
            :for={suggestion <- @dismissed_suggestions}
            id={"dismissed-#{suggestion_external_id(suggestion)}"}
            class="theme-surface-accent flex flex-wrap items-center justify-between gap-3 px-4 py-3"
            data-suggestion-id={suggestion_external_id(suggestion)}
            data-suggestion-state="dismissed"
          >
            <div class="min-w-0">
              <p class="break-words font-medium text-theme-on-surface">{suggestion_name(suggestion)}</p>
              <p class="break-all text-sm text-theme-on-surface-muted">{suggestion.canonical_url}</p>
            </div>
            <.button
              id={"restore-suggestion-#{suggestion_external_id(suggestion)}"}
              type="button"
              variant="secondary"
              phx-click="restore"
              phx-value-external_channel_id={suggestion_external_id(suggestion)}
              data-action="restore"
              aria-label={"Unblock #{suggestion_name(suggestion)}"}
            >
              Unblock
            </.button>
          </li>
        </ul>
      </section>
    </div>
    """
  end

  defp queue_scan(socket, origin \\ :scan)
  defp queue_scan(%{assigns: %{scan_busy: true}} = socket, _origin), do: {:noreply, socket}

  defp queue_scan(socket, origin) do
    case Worker.kickoff(load_more: origin == :load_more) do
      {:ok, _job} ->
        {:noreply,
         assign(socket,
           scan_busy: true,
           scan_status: :queued,
           scan_origin: origin,
           load_more_known_ids: known_ids_for_origin(origin),
           notice: "Discovery scan queued. Suggestions will refresh when it completes."
         )}

      {:error, :duplicate_job} ->
        {:noreply,
         assign(socket,
           scan_busy: true,
           scan_status: :duplicate,
           scan_origin: origin,
           load_more_known_ids: known_ids_for_origin(origin),
           notice: "A discovery scan is already queued or running."
         )}

      {:error, _reason} ->
        {:noreply,
         assign(socket,
           scan_busy: false,
           scan_status: :error,
           scan_origin: nil,
           load_more_known_ids: nil,
           notice: "Discovery scan could not be queued."
         )}
    end
  end

  defp known_ids_for_origin(:load_more) do
    [states: [:validated]]
    |> Discovery.list_suggestions()
    |> MapSet.new(& &1.id)
  end

  defp known_ids_for_origin(_origin), do: nil

  defp refresh_suggestions(socket) do
    limit = socket.assigns.suggestion_limit
    suggestions = Discovery.list_suggestions(states: [:validated], limit: limit + 1)
    {visible_suggestions, remaining} = Enum.split(suggestions, limit)

    assign(socket,
      visible_suggestions: visible_suggestions,
      more_suggestions: remaining != [],
      dismissed_suggestions: Discovery.list_dismissed_suggestions()
    )
  end

  defp suggestion_from_params(%{"external_channel_id" => external_channel_id})
       when is_binary(external_channel_id) do
    Discovery.get_suggestion_by_external_channel_id(external_channel_id)
  end

  defp suggestion_from_params(%{"suggestion_id" => suggestion_id}), do: Discovery.get_suggestion(suggestion_id)
  defp suggestion_from_params(%{"id" => suggestion_id}), do: Discovery.get_suggestion(suggestion_id)
  defp suggestion_from_params(_params), do: nil

  defp update_suggestion(socket, params, update_fun, success_message) do
    case suggestion_from_params(params) do
      %Suggestion{} = suggestion ->
        case update_fun.(suggestion) do
          {:ok, _updated_suggestion} ->
            {:noreply,
             socket
             |> refresh_suggestions()
             |> assign(notice: success_message)}

          {:error, _changeset} ->
            {:noreply, assign(socket, notice: "The suggestion could not be updated.")}
        end

      nil ->
        {:noreply, assign(socket, notice: "This suggestion is no longer available.")}
    end
  end

  defp source_new_path(%Suggestion{} = suggestion) do
    ~p"/sources/new?#{[original_url: suggestion.canonical_url || "", custom_name: suggestion.channel_name || "", source_type: "channel"]}"
  end

  defp suggestion_external_id(%{external_channel_id: external_channel_id}), do: external_channel_id

  defp suggestion_name(%{channel_name: channel_name}) when is_binary(channel_name) and channel_name != "",
    do: channel_name

  defp suggestion_name(%{external_channel_id: external_channel_id}), do: external_channel_id

  defp suggestion_artwork_url(%{artwork_url: artwork_url}) when is_binary(artwork_url) and artwork_url != "",
    do: artwork_url

  defp suggestion_artwork_url(_suggestion), do: nil

  defp suggestion_dom_id(suggestion), do: "discovery-suggestion-#{suggestion_external_id(suggestion)}"

  defp setting_label(true), do: "Enabled"
  defp setting_label(false), do: "Disabled"
  defp setting_label(_value), do: "Unknown"

  defp setting_badge_class(true), do: "theme-badge-success"
  defp setting_badge_class(false), do: "theme-badge-warning"
  defp setting_badge_class(_value), do: "theme-badge-warning"

  defp scan_button_label(true, :duplicate), do: "Scan already queued"
  defp scan_button_label(true, _status), do: "Scan queued"
  defp scan_button_label(false, _status), do: "Scan now"

  defp scan_status_label(:idle), do: "Ready to scan."
  defp scan_status_label(:queued), do: "Scan queued."
  defp scan_status_label(:busy), do: "Scan in progress."
  defp scan_status_label(:duplicate), do: "A scan is already queued or running."
  defp scan_status_label(:completed), do: "Scan completed."
  defp scan_status_label(:disabled), do: "Scheduled discovery is disabled."
  defp scan_status_label(:error), do: "Scan could not be queued."
  defp scan_status_label(_status), do: "Discovery status unavailable."

  defp scan_status_class(status) when status in [:queued, :busy], do: "theme-status-info"
  defp scan_status_class(:completed), do: "theme-status-success"
  defp scan_status_class(status) when status in [:duplicate, :disabled], do: "theme-status-warning"
  defp scan_status_class(:error), do: "theme-status-error"
  defp scan_status_class(_status), do: "text-theme-on-surface-muted"

  defp completion_status(%{status: :disabled}), do: :disabled
  defp completion_status(%{"status" => "disabled"}), do: :disabled
  defp completion_status(%{status: :failed}), do: :error
  defp completion_status(%{"status" => "failed"}), do: :error
  defp completion_status(_payload), do: :completed

  defp completion_notice(_payload, _origin, _known_ids, :disabled),
    do: "Discovery is disabled in Settings. Manual scans remain available."

  defp completion_notice(_payload, _origin, _known_ids, :error),
    do: "Discovery scan failed. Try again when ready."

  defp completion_notice(payload, :load_more, %MapSet{} = known_ids, :completed) do
    if has_new_validated_suggestion?(known_ids) do
      completion_notice(payload)
    else
      "No new channels found. Discovery reads your sources' descriptions and featured channels, so adding sources gives it more to work with."
    end
  end

  defp completion_notice(payload, _origin, _known_ids, _status), do: completion_notice(payload)

  defp completion_notice(%{inserted_count: 0}),
    do: "Scan completed. No eligible new suggestions were found."

  defp completion_notice(%{inserted_count: 1}),
    do: "Scan completed. 1 suggestion is available from this scan."

  defp completion_notice(%{inserted_count: count}) when is_integer(count),
    do: "Scan completed. #{count} suggestions are available from this scan."

  defp completion_notice(_payload), do: "Discovery scan completed. Suggestions refreshed."

  defp has_new_validated_suggestion?(known_ids) do
    [states: [:validated]]
    |> Discovery.list_suggestions()
    |> Enum.any?(fn suggestion -> not MapSet.member?(known_ids, suggestion.id) end)
  end
end
