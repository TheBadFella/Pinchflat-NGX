defmodule PinchflatWeb.Sources.MediaItemTableLive do
  use PinchflatWeb, :live_view
  on_mount PinchflatWeb.Plugs.PostgresMigrationGate
  use Pinchflat.Media.MediaQuery
  import Ecto.Query, warn: false
  require Logger

  alias Pinchflat.Downloading.DownloadingHelpers
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Media
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Repo
  alias Pinchflat.Sources
  alias Pinchflat.Tasks
  alias Pinchflat.Tasks.Task
  alias Pinchflat.Utils.NumberUtils
  alias PinchflatWeb.MediaItems.MediaItemHTML
  alias PinchflatWeb.Helpers.JobActionHelpers
  alias PinchflatWeb.Helpers.MediaCleanupHelpers

  @limit System.get_env("PAGINATION_LIMIT", "20") |> String.to_integer()
  @refresh_throttle_ms 1_000
  @error_type_filters %{"all" => nil, "transient" => :transient, "permanent" => :permanent}
  @watch_filters %{
    "all" => :all,
    "changed_or_unavailable" => :changed_or_unavailable,
    "changed" => :changed,
    "unlisted" => :unlisted,
    "unavailable" => :unavailable,
    "check_failed" => :check_failed
  }

  attr :watch_filter, :string, required: true

  def watch_filter(assigns) do
    ~H"""
    <form id="source-watch-filter" phx-change="filter_watch_state" class="w-full min-w-0 sm:w-auto">
      <.input
        type="select"
        id="source-watch-filter-select"
        name="watch_filter"
        aria_label="Watch state"
        align="right"
        value={@watch_filter}
        options={[
          {"All downloaded", "all"},
          {"Changed or unavailable", "changed_or_unavailable"},
          {"Changed or suspected", "changed"},
          {"Unlisted now", "unlisted"},
          {"Private or unavailable", "unavailable"},
          {"Inconclusive remote check", "check_failed"}
        ]}
        inputclass="min-h-10 w-full min-w-0 text-sm sm:w-auto"
      />
    </form>
    """
  end

  attr :media_item, :map, required: true

  defp download_format(assigns) do
    assigns =
      assign(assigns,
        downloaded: MediaItemHTML.downloaded_format(assigns.media_item),
        offered: MediaItemHTML.offered_format(assigns.media_item)
      )

    ~H"""
    <div :if={@downloaded || @offered} class="mt-1 space-y-0.5 break-words text-xs text-theme-on-surface-muted">
      <p :if={@downloaded}>Downloaded as {@downloaded}</p>

      <p :if={@offered}>YouTube offered {@offered}</p>
    </div>
    """
  end

  attr :transient_failure_count, :integer, default: 0
  attr :permanent_failure_count, :integer, default: 0

  defp failed_retry_controls(assigns) do
    ~H"""
    <div
      :if={@transient_failure_count > 0 or @permanent_failure_count > 0}
      class="flex w-full flex-col gap-2 sm:w-auto sm:flex-row sm:items-center"
    >
      <.button
        :if={@transient_failure_count > 0}
        type="button"
        rounding="rounded-m3-sm"
        class="w-full text-sm sm:w-auto"
        phx-click="retry_all_failed"
        data-confirm="Retry all transiently failed downloads for this source? They go to the back of the queue."
      >
        <.icon name="hero-arrow-path" class="mr-1 h-4 w-4" /> Retry Transient Failed
      </.button>

      <.button
        :if={@permanent_failure_count > 0}
        type="button"
        variant="warning"
        rounding="rounded-m3-sm"
        class="w-full text-sm sm:w-auto"
        phx-click="force_retry_permanent"
        data-confirm="Force retry all permanently failed downloads? This will re-attempt downloads that were previously marked unrecoverable."
      >
        <.icon name="hero-arrow-path" class="mr-1 h-4 w-4" /> Force Retry Permanent
      </.button>
    </div>
    """
  end

  def render(%{total_record_count: 0, error_type_filter: "all", watch_filter: "all"} = assigns) do
    ~H"""
    <.action_feedback feedback={@action_feedback} />
    <.delete_toast toast={@delete_toast} />
    <div class="mb-4 flex flex-col gap-3 sm:flex-row sm:items-center">
      <.icon_button icon_name="hero-arrow-path" class="h-10 w-10" phx-click="reload_page" tooltip="Refresh" />
      <p class="ml-2">Nothing Here!</p>
      <.watch_filter :if={@media_state == "downloaded" and @watch_filter != "all"} watch_filter={@watch_filter} />
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div>
      <.action_feedback feedback={@action_feedback} />
      <.delete_toast toast={@delete_toast} />
      <header class="mb-4 flex flex-wrap items-center gap-3">
        <span class="mr-auto flex items-center">
          <.icon_button icon_name="hero-arrow-path" class="h-10 w-10" phx-click="reload_page" tooltip="Refresh" />
          <span class="mx-2 whitespace-nowrap">
            <span class="max-sm:sr-only">Showing</span>
            <.localized_number number={length(@records)} /> of <.localized_number number={@filtered_record_count} />
          </span>
        </span>

        <.view_toggle
          :if={@media_state == "downloaded"}
          label="Media layout"
          selected={@view_mode}
          choices={[{"list", "List", "hero-list-bullet"}, {"grid", "Grid", "hero-squares-2x2"}]}
          event="view_change"
        />

        <div class="flex w-full flex-col gap-3 sm:w-auto sm:flex-row sm:flex-wrap sm:items-center">
          <.failed_retry_controls
            :if={@media_state == "failed"}
            transient_failure_count={@transient_failure_count}
            permanent_failure_count={@permanent_failure_count}
          />

          <.watch_filter :if={@media_state == "downloaded"} watch_filter={@watch_filter} />

          <form :if={@media_state == "failed"} id="source-error-type-filter" phx-change="filter_error_type">
            <.input
              type="select"
              id="source-error-type"
              name="error_type"
              aria_label="Failure type"
              align="right"
              value={@error_type_filter}
              options={[
                {"All failures", "all"},
                {"Transient failures", "transient"},
                {"Permanent failures", "permanent"}
              ]}
              inputclass="min-h-10 text-sm w-full sm:w-44"
            />
          </form>

          <div class="theme-surface-accent rounded-m3-sm">
            <div class="relative">
              <span class="absolute left-3 top-1/2 flex -translate-y-1/2 text-theme-on-surface-muted">
                <.icon name="hero-magnifying-glass" />
              </span>
              <%!-- The id must be unique because this LiveView renders once per media-state tab --%>
              <form id={"media-search-form-#{@media_state}"} phx-change="search_term" phx-submit="search_term">
                <input
                  type="text"
                  name="q"
                  value={@search_term}
                  placeholder="Search in table..."
                  class="w-full border-0 bg-transparent py-3 pl-10 pr-4 text-theme-on-surface placeholder:text-theme-on-surface-muted focus:ring-0 focus:outline-none"
                  phx-debounce="200"
                />
              </form>
            </div>
          </div>
        </div>
      </header>

      <div :if={@filtered_record_count == 0} class="theme-surface-accent space-y-3 rounded-m3-sm p-4">
        <p>No media matches your search. Try another search or change the filter.</p>
      </div>

      <div :for={group <- @grouped_records} class="space-y-4">
        <section
          class="theme-surface-accent rounded-m3-lg"
          x-data={"{ open: #{group.open?} }"}
        >
          <h3>
            <button
              type="button"
              class="flex w-full items-center justify-between gap-3 px-4 py-3 text-left text-base font-semibold text-theme-on-surface focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-theme-primary sm:px-5"
              aria-controls={year_content_id(@media_state, group.year)}
              aria-expanded={to_string(group.open?)}
              aria-label={"Toggle #{year_label(group.year)} media"}
              x-bind:aria-expanded="open.toString()"
              x-on:click="open = !open"
            >
              <span>{year_label(group.year)}</span>
              <.icon
                name="hero-chevron-down"
                class="h-5 w-5 shrink-0 text-theme-on-surface-muted transition"
                x-bind:class="open ? 'rotate-180' : ''"
                aria-hidden="true"
              />
            </button>
          </h3>

          <div
            id={year_content_id(@media_state, group.year)}
            class="border-t border-theme-outline/50 px-2 pb-2 pt-2 sm:px-3"
            x-cloak
            x-show="open"
          >
            <div class={
              if @view_mode == "grid",
                do: "grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3",
                else: "space-y-4 md:hidden"
            }>
              <article :for={media_item <- group.records} class="theme-surface-accent space-y-4 rounded-m3-lg p-4">
                <div class="relative">
                  <.media_thumbnail media_item={media_item} size="card" />
                  <div :if={@media_state == "downloaded"} class="absolute right-2 top-2 flex items-center gap-1">
                    <.icon_button
                      href={~p"/sources/#{@source.id}/media/#{media_item.id}/edit"}
                      icon_name="hero-pencil-square"
                      tooltip="Edit"
                      size="compact"
                      aria-label={"Edit #{media_item.title}"}
                    />
                    <.media_delete_button media_item={media_item} tooltip_position="bottom" />
                  </div>
                </div>

                <div class="flex flex-col gap-3">
                  <div class="min-w-0 flex-1 space-y-2">
                    <div
                      :if={@media_state == "pending"}
                      class="text-xs font-medium uppercase tracking-wide text-theme-on-surface-muted"
                    >
                      Queue #{Map.get(@queue_positions, media_item.id, "-")}
                    </div>

                    <div class="flex flex-wrap items-start gap-2">
                      <.failure_badge :if={@media_state == "failed"} error_type={media_item.error_type} />
                      <div class="w-full min-w-0">
                        <.subtle_link href={~p"/sources/#{@source.id}/media/#{media_item.id}"}>
                          <span class="block whitespace-normal break-words font-medium text-theme-on-surface">
                            {media_item.title}
                          </span>
                        </.subtle_link>
                        <.download_format :if={@media_state == "downloaded"} media_item={media_item} />
                      </div>
                    </div>
                  </div>

                  <div class="flex items-center gap-2">
                    <.icon_button
                      :if={@media_state not in ["downloaded", "failed"]}
                      icon_name="hero-arrow-down-tray"
                      class="h-10 w-10"
                      phx-click="force_download"
                      phx-value-media-id={media_item.id}
                      data-confirm={MediaCleanupHelpers.download_confirmation(media_item, @source)}
                      tooltip="Force Download"
                      tooltip_position="bottom-left"
                    />
                    <.icon_button
                      :if={@media_state == "failed" and media_item.error_type != :permanent}
                      icon_name="hero-arrow-path"
                      class="h-10 w-10"
                      phx-click="retry_download"
                      phx-value-media-id={media_item.id}
                      data-confirm={
                        MediaCleanupHelpers.download_confirmation(media_item, @source, "Retry this download now?")
                      }
                      tooltip="Retry Now"
                      tooltip_position="bottom-left"
                    />
                    <.icon_button
                      :if={@media_state == "failed" and media_item.error_type == :permanent}
                      icon_name="hero-arrow-path"
                      class="h-10 w-10"
                      phx-click="force_download"
                      phx-value-media-id={media_item.id}
                      data-confirm={
                        MediaCleanupHelpers.download_confirmation(
                          media_item,
                          @source,
                          "Force a retry of this permanent failure?"
                        )
                      }
                      tooltip="Force Retry"
                      tooltip_position="bottom-left"
                    />
                    <.icon_button
                      :if={Map.has_key?(@tasks_by_media_item_id, media_item.id)}
                      icon_name="hero-stop-solid"
                      variant="danger"
                      class="h-10 w-10"
                      phx-click="stop_download"
                      phx-value-task-id={Map.fetch!(@tasks_by_media_item_id, media_item.id).id}
                      phx-value-media-id={media_item.id}
                      data-confirm="Are you sure you want to stop this download?"
                      tooltip="Stop Download"
                      tooltip_position="bottom-left"
                    />
                    <.icon_link
                      :if={@media_state != "downloaded"}
                      href={~p"/sources/#{@source.id}/media/#{media_item.id}/edit"}
                      icon="hero-pencil-square"
                      aria-label="Edit"
                    />
                  </div>
                </div>

                <.download_failure
                  :if={media_item.last_error}
                  media_item={media_item}
                  task={Map.get(@tasks_by_media_item_id, media_item.id)}
                />
                <dl class="grid grid-cols-1 gap-3 text-sm">
                  <div class="flex flex-wrap items-start justify-between gap-x-3 gap-y-1">
                    <dt class="shrink-0 text-theme-on-surface-muted">Upload Date</dt>

                    <dd class="ml-auto min-w-0 max-w-full shrink-0 break-words text-right text-theme-on-surface">
                      {upload_date_label(media_item.uploaded_at)}
                    </dd>
                  </div>

                  <div class="flex flex-wrap items-start justify-between gap-x-3 gap-y-1">
                    <dt class="shrink-0 text-theme-on-surface-muted">Availability</dt>

                    <dd class="ml-auto shrink-0 text-right">
                      <.availability_badge availability={media_item.availability} />
                    </dd>
                  </div>

                  <div class="flex flex-wrap items-start justify-between gap-x-3 gap-y-1">
                    <dt class="shrink-0 text-theme-on-surface-muted">Size / Progress</dt>

                    <dd class="ml-auto min-w-0 max-w-full shrink-0 break-words text-right text-theme-on-surface">
                      <.progress_details media_item={media_item} task={Map.get(@tasks_by_media_item_id, media_item.id)} />
                    </dd>
                  </div>

                  <div :if={@media_state == "other"} class="flex flex-wrap items-start justify-between gap-x-3 gap-y-1">
                    <dt class="shrink-0 text-theme-on-surface-muted">Status</dt>

                    <dd class="ml-auto min-w-0 max-w-full shrink-0 break-words text-right text-theme-on-surface">
                      <% status = media_status(media_item, Map.get(@tasks_by_media_item_id, media_item.id)) %>
                      <.tooltip tooltip={status.tooltip} position="bottom-right" tooltip_class="w-64">
                        <span class={["flex items-center gap-1.5", status.class]}>
                          <.icon name={status.icon} class="w-5 h-5 shrink-0" /> <span>{status.label}</span>
                        </span>
                      </.tooltip>
                    </dd>
                  </div>
                </dl>
              </article>
            </div>

            <div :if={@view_mode == "list"} class="hidden md:block">
              <.table rows={group.records}>
                <:col :let={media_item} :if={@media_state == "pending"} label="#" class="w-16 text-center">
                  {Map.get(@queue_positions, media_item.id, "-")}
                </:col>

                <:col :let={media_item} label="Title" class="max-w-sm">
                  <div class="flex items-start gap-3">
                    <.media_thumbnail media_item={media_item} size="row" />

                    <section class="flex min-h-16 min-w-0 flex-1 flex-col justify-center gap-2">
                      <div class="flex items-center gap-2">
                        <.failure_badge :if={@media_state == "failed"} error_type={media_item.error_type} />
                        <.icon_button
                          :if={@media_state not in ["downloaded", "failed"]}
                          icon_name="hero-arrow-down-tray"
                          class="h-10 w-10"
                          phx-click="force_download"
                          phx-value-media-id={media_item.id}
                          data-confirm={MediaCleanupHelpers.download_confirmation(media_item, @source)}
                          tooltip="Force Download"
                          tooltip_position="bottom-left"
                        />
                        <.icon_button
                          :if={@media_state == "failed" and media_item.error_type != :permanent}
                          icon_name="hero-arrow-path"
                          class="h-10 w-10"
                          phx-click="retry_download"
                          phx-value-media-id={media_item.id}
                          data-confirm={
                            MediaCleanupHelpers.download_confirmation(media_item, @source, "Retry this download now?")
                          }
                          tooltip="Retry Now"
                          tooltip_position="bottom-left"
                        />
                        <.icon_button
                          :if={@media_state == "failed" and media_item.error_type == :permanent}
                          icon_name="hero-arrow-path"
                          class="h-10 w-10"
                          phx-click="force_download"
                          phx-value-media-id={media_item.id}
                          data-confirm={
                            MediaCleanupHelpers.download_confirmation(
                              media_item,
                              @source,
                              "Force a retry of this permanent failure?"
                            )
                          }
                          tooltip="Force Retry"
                          tooltip_position="bottom-left"
                        />
                        <.subtle_link href={~p"/sources/#{@source.id}/media/#{media_item.id}"}>
                          <span class="block whitespace-normal break-words">{media_item.title}</span>
                        </.subtle_link>
                      </div>
                      <.download_format :if={@media_state == "downloaded"} media_item={media_item} />
                      <.download_failure
                        :if={media_item.last_error}
                        media_item={media_item}
                        task={Map.get(@tasks_by_media_item_id, media_item.id)}
                      />
                    </section>
                  </div>
                </:col>

                <:col :let={media_item} :if={@media_state == "other"} label="Status">
                  <% status = media_status(media_item, Map.get(@tasks_by_media_item_id, media_item.id)) %>
                  <.tooltip tooltip={status.tooltip} position="bottom-right" tooltip_class="w-64">
                    <span class={["flex items-center gap-1.5", status.class]}>
                      <.icon name={status.icon} class="w-5 h-5 shrink-0" /> <span>{status.label}</span>
                    </span>
                  </.tooltip>
                </:col>

                <:col :let={media_item} label="Availability">
                  <.availability_badge availability={media_item.availability} />
                </:col>

                <:col :let={media_item} label="Upload Date">{upload_date_label(media_item.uploaded_at)}</:col>

                <:col :let={media_item} label="Size / Progress">
                  <.progress_details media_item={media_item} task={Map.get(@tasks_by_media_item_id, media_item.id)} />
                </:col>

                <:col :let={media_item} :if={@any_actions?} label="Action">
                  <.icon_button
                    :if={Map.has_key?(@tasks_by_media_item_id, media_item.id)}
                    icon_name="hero-stop-solid"
                    variant="danger"
                    class="h-10 w-10"
                    phx-click="stop_download"
                    phx-value-task-id={Map.fetch!(@tasks_by_media_item_id, media_item.id).id}
                    phx-value-media-id={media_item.id}
                    data-confirm="Are you sure you want to stop this download?"
                    tooltip="Stop Download"
                    tooltip_position="bottom-left"
                  />
                  <span :if={!Map.has_key?(@tasks_by_media_item_id, media_item.id)} class="text-theme-on-surface-muted">-</span>
                </:col>

                <:col :let={media_item} label="" class="align-middle text-right">
                  <div class="flex items-center justify-end gap-3">
                    <.tooltip tooltip="Edit" position="top" tooltip_class="text-nowrap">
                      <.icon_link
                        href={~p"/sources/#{@source.id}/media/#{media_item.id}/edit"}
                        icon="hero-pencil-square"
                        aria-label={"Edit #{media_item.title}"}
                        class={if @media_state == "downloaded", do: "mx-1", else: "mr-4"}
                      />
                    </.tooltip>
                    <.media_delete_button :if={@media_state == "downloaded"} media_item={media_item} class="mr-3" />
                  </div>
                </:col>
              </.table>
            </div>
          </div>
        </section>
      </div>

      <section class="flex justify-center mt-5">
        <.live_pagination_controls page_number={@page} total_pages={@total_pages} />
      </section>

      <.media_delete_dialog :if={@media_state == "downloaded"} media_item={@delete_media_item} />
    </div>
    """
  end

  def mount(_params, session, socket) do
    if connected?(socket) do
      PinchflatWeb.Endpoint.subscribe(reload_topic(session["source_id"]))
      PinchflatWeb.Endpoint.subscribe("job:state")
      PinchflatWeb.Endpoint.subscribe("job:progress")
    end

    page = 1
    media_state = session["media_state"]

    source =
      session["source_id"]
      |> Sources.get_source!()
      |> Repo.preload(:media_profile)

    error_type_filter = "all"
    watch_filter = "all"
    base_query = generate_base_query(source, media_state, error_type_filter, watch_filter)
    pagination_attrs = fetch_pagination_attributes(base_query, page, nil, media_state, source)

    new_assigns =
      Map.merge(
        pagination_attrs,
        %{
          base_query: base_query,
          source: source,
          media_state: media_state,
          error_type_filter: error_type_filter,
          view_mode: "list",
          watch_filter: watch_filter
        }
      )

    {:ok, socket |> assign(new_assigns) |> assign(action_feedback: nil, delete_media_item: nil, delete_toast: nil)}
  end

  def handle_event("view_change", %{"view" => view}, %{assigns: %{media_state: "downloaded"}} = socket)
      when view in ~w(list grid) do
    {:noreply, assign(socket, :view_mode, view)}
  end

  def handle_event("view_change", _params, socket), do: {:noreply, socket}

  def handle_event("page_change", %{"direction" => direction}, %{assigns: assigns} = socket) do
    direction = if direction == "inc", do: 1, else: -1
    new_page = assigns.page + direction

    new_assigns =
      fetch_pagination_attributes(
        assigns.base_query,
        new_page,
        assigns.search_term,
        assigns.media_state,
        assigns.source
      )

    {:noreply, assign(socket, new_assigns)}
  end

  def handle_event("search_term", params, socket) do
    search_term = Map.get(params, "q", nil)

    new_assigns =
      fetch_pagination_attributes(
        socket.assigns.base_query,
        1,
        search_term,
        socket.assigns.media_state,
        socket.assigns.source
      )

    {:noreply, assign(socket, new_assigns)}
  end

  def handle_event("filter_error_type", %{"error_type" => error_type}, socket) do
    error_type_filter = if Map.has_key?(@error_type_filters, error_type), do: error_type, else: "all"

    base_query =
      generate_base_query(
        socket.assigns.source,
        socket.assigns.media_state,
        error_type_filter,
        socket.assigns.watch_filter
      )

    pagination_attrs =
      fetch_pagination_attributes(
        base_query,
        1,
        socket.assigns.search_term,
        socket.assigns.media_state,
        socket.assigns.source
      )

    {:noreply,
     assign(
       socket,
       Map.put(pagination_attrs, :base_query, base_query) |> Map.put(:error_type_filter, error_type_filter)
     )}
  end

  def handle_event("filter_watch_state", %{"watch_filter" => watch_filter}, socket) do
    watch_filter = if Map.has_key?(@watch_filters, watch_filter), do: watch_filter, else: "all"

    base_query =
      generate_base_query(
        socket.assigns.source,
        socket.assigns.media_state,
        socket.assigns.error_type_filter,
        watch_filter
      )

    pagination_attrs =
      fetch_pagination_attributes(
        base_query,
        1,
        socket.assigns.search_term,
        socket.assigns.media_state,
        socket.assigns.source
      )

    {:noreply,
     assign(
       socket,
       Map.put(pagination_attrs, :base_query, base_query) |> Map.put(:watch_filter, watch_filter)
     )}
  end

  def handle_event("force_download", %{"media-id" => media_id}, socket) do
    media_item = Media.get_media_item!(media_id)
    result = MediaDownloadWorker.kickoff_with_task(media_item, %{force: true, reset_last_error: true})
    broadcast_reload(socket)

    {:noreply, assign(socket, :action_feedback, JobActionHelpers.feedback(result))}
  end

  def handle_event("retry_download", %{"media-id" => media_id}, socket) do
    media_item = Media.get_media_item!(media_id)
    result = MediaDownloadWorker.kickoff_with_task(media_item, %{reset_last_error: true})
    broadcast_reload(socket)

    {:noreply, assign(socket, :action_feedback, JobActionHelpers.feedback(result))}
  end

  def handle_event("retry_all_failed", _params, socket) do
    results = DownloadingHelpers.retry_failed_download_tasks(socket.assigns.source)
    broadcast_reload(socket)

    {:noreply, assign(socket, :action_feedback, JobActionHelpers.feedback(results))}
  end

  def handle_event("force_retry_permanent", _params, socket) do
    results = DownloadingHelpers.force_retry_permanent_download_tasks(socket.assigns.source)
    broadcast_reload(socket)

    {:noreply, assign(socket, :action_feedback, JobActionHelpers.feedback(results))}
  end

  def handle_event("confirm_delete_media", %{"id" => id}, %{assigns: %{media_state: "downloaded"}} = socket) do
    {:noreply, assign(socket, :delete_media_item, source_media_item(socket, id))}
  end

  def handle_event("cancel_delete_media", _params, socket), do: {:noreply, assign(socket, :delete_media_item, nil)}

  def handle_event("delete_media", %{"id" => id} = params, %{assigns: %{media_state: "downloaded"}} = socket) do
    socket = assign(socket, :delete_media_item, nil)

    case source_media_item(socket, id) do
      nil ->
        {:noreply, assign(socket, :delete_toast, delete_toast(:error, "That video no longer exists."))}

      media_item ->
        prevent_download = params["prevent_download"] == "true"
        result = Media.delete_media_files(media_item, %{prevent_download: prevent_download})
        broadcast_reload(socket)

        {:noreply, assign(socket, :delete_toast, delete_feedback(result, media_item, prevent_download))}
    end
  end

  def handle_event(event, _params, socket) when event in ~w(confirm_delete_media delete_media), do: {:noreply, socket}

  def handle_event("stop_download", %{"task-id" => task_id}, socket) do
    task = Repo.get(Task, task_id)

    if task do
      {:ok, _task} = Tasks.delete_task(task)
      broadcast_reload(socket)
    end

    {:noreply, socket}
  end

  # This, along with the handle_info below, is a pattern to reload _all_
  # tables for this source rather than just the one that triggered the reload.
  def handle_event("reload_page", _params, socket) do
    broadcast_reload(socket)

    {:noreply, socket}
  end

  def handle_info(%{topic: "media_table:" <> _source_id, event: "reload"}, socket) do
    {:noreply, refresh_records(socket)}
  end

  def handle_info(%{topic: "job:state", event: "change", payload: payload}, %{assigns: assigns} = socket)
      when is_map(payload) do
    if refresh_required?(assigns, payload), do: {:noreply, throttled_refresh(socket)}, else: {:noreply, socket}
  end

  def handle_info(%{topic: "job:state", event: "change"}, socket) do
    {:noreply, throttled_refresh(socket)}
  end

  def handle_info(:throttled_refresh, socket) do
    socket = assign(socket, :refresh_pending, false)

    if socket.assigns[:refresh_stale] do
      {:noreply, socket |> assign(:refresh_stale, false) |> refresh_records()}
    else
      {:noreply, socket}
    end
  end

  def handle_info(%{topic: "job:progress", event: "update", payload: payload}, socket) when is_map(payload) do
    updated_tasks =
      update_task_progress(socket.assigns.tasks_by_media_item_id, socket.assigns.records, payload)

    {:noreply, assign(socket, :tasks_by_media_item_id, updated_tasks)}
  end

  def handle_info(%{topic: "job:progress", event: "update"}, socket) do
    {:noreply, socket}
  end

  @doc false
  def reload_topic(source_id), do: "media_table:#{source_id}"

  defp broadcast_reload(socket) do
    PinchflatWeb.Endpoint.broadcast(reload_topic(socket.assigns.source.id), "reload", nil)
  end

  defp refresh_records(%{assigns: assigns} = socket) do
    assign(
      socket,
      fetch_pagination_attributes(
        assigns.base_query,
        assigns.page,
        assigns.search_term,
        assigns.media_state,
        assigns.source
      )
    )
  end

  # Refreshes at once, then at most once more when the window ends, so a burst of job events costs two refetches.
  defp throttled_refresh(socket) do
    if socket.assigns[:refresh_pending] do
      assign(socket, :refresh_stale, true)
    else
      Process.send_after(self(), :throttled_refresh, @refresh_throttle_ms)

      socket
      |> assign(refresh_pending: true, refresh_stale: false)
      |> refresh_records()
    end
  end

  defp fetch_pagination_attributes(base_query, page, "", media_state, source),
    do: fetch_pagination_attributes(base_query, page, nil, media_state, source)

  defp fetch_pagination_attributes(base_query, page, nil, media_state, source) do
    total_record_count = Repo.aggregate(base_query, :count, :id)
    total_pages = max(ceil(total_record_count / @limit), 1)
    page = NumberUtils.clamp(page, 1, total_pages)
    permanent_failure_count = permanent_failure_count(source, media_state)
    transient_failure_count = transient_failure_count(source, media_state)

    if media_state == "pending" do
      records =
        base_query
        |> order_pending_media()
        |> fetch_records(page)
        |> Repo.all()

      build_pagination_attrs(
        %{
          page: page,
          total_pages: total_pages,
          records: records,
          search_term: nil,
          total_record_count: total_record_count,
          filtered_record_count: total_record_count,
          permanent_failure_count: permanent_failure_count,
          transient_failure_count: transient_failure_count
        },
        media_state,
        base_query
      )
    else
      records =
        fetch_records(base_query, page)
        |> order_by(desc: :uploaded_at, desc: :id)
        |> Repo.all()

      build_pagination_attrs(
        %{
          page: page,
          total_pages: total_pages,
          records: records,
          search_term: nil,
          total_record_count: total_record_count,
          filtered_record_count: total_record_count,
          permanent_failure_count: permanent_failure_count,
          transient_failure_count: transient_failure_count
        },
        media_state,
        base_query
      )
    end
  end

  defp fetch_pagination_attributes(base_query, page, search_term, media_state, source) do
    filtered_base_query = filtered_base_query(base_query, search_term)

    total_record_count = Repo.aggregate(base_query, :count, :id)
    filtered_record_count = Repo.aggregate(filtered_base_query, :count, :id)
    total_pages = max(ceil(filtered_record_count / @limit), 1)
    page = NumberUtils.clamp(page, 1, total_pages)
    permanent_failure_count = permanent_failure_count(source, media_state)
    transient_failure_count = transient_failure_count(source, media_state)

    if media_state == "pending" do
      records =
        filtered_base_query
        |> order_pending_media()
        |> fetch_records(page)
        |> Repo.all()

      build_pagination_attrs(
        %{
          page: page,
          total_pages: total_pages,
          records: records,
          search_term: search_term,
          total_record_count: total_record_count,
          filtered_record_count: filtered_record_count,
          permanent_failure_count: permanent_failure_count,
          transient_failure_count: transient_failure_count
        },
        media_state,
        filtered_base_query
      )
    else
      records =
        fetch_records(filtered_base_query, page)
        |> MediaQuery.order_by_search_relevance(search_term)
        |> order_by(desc: :uploaded_at, desc: :id)
        |> Repo.all()

      build_pagination_attrs(
        %{
          page: page,
          total_pages: total_pages,
          records: records,
          search_term: search_term,
          total_record_count: total_record_count,
          filtered_record_count: filtered_record_count,
          permanent_failure_count: permanent_failure_count,
          transient_failure_count: transient_failure_count
        },
        media_state,
        filtered_base_query
      )
    end
  end

  defp transient_failure_count(source, "failed") do
    MediaQuery.new()
    |> where(
      ^dynamic(
        ^MediaQuery.for_source(source) and ^MediaQuery.download_failed() and
          not (^MediaQuery.permanent_failure())
      )
    )
    |> Repo.aggregate(:count, :id)
  end

  defp transient_failure_count(_source, _media_state), do: 0

  defp permanent_failure_count(source, "failed") do
    MediaQuery.new()
    |> where(^dynamic(^MediaQuery.for_source(source) and ^MediaQuery.permanent_failure()))
    |> Repo.aggregate(:count, :id)
  end

  defp permanent_failure_count(_source, _media_state), do: 0

  defp fetch_records(base_query, page) do
    offset = (page - 1) * @limit

    base_query
    |> limit(^@limit)
    |> offset(^offset)
  end

  defp generate_base_query(source, media_state, error_type_filter, watch_filter) do
    query = generate_base_query_for_state(source, media_state)

    cond do
      media_state == "failed" -> where(query, ^error_type_condition(error_type_filter))
      media_state == "downloaded" -> where(query, ^MediaQuery.watch_filter(watch_filter_atom(watch_filter)))
      true -> query
    end
  end

  defp watch_filter_atom(filter), do: Map.fetch!(@watch_filters, filter)

  defp generate_base_query_for_state(source, "pending") do
    MediaQuery.new()
    |> select(^select_fields())
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic(^MediaQuery.for_source(source) and ^MediaQuery.pending()))
  end

  defp generate_base_query_for_state(source, "failed") do
    MediaQuery.new()
    |> select(^select_fields())
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic(^MediaQuery.for_source(source) and ^MediaQuery.download_failed()))
  end

  defp generate_base_query_for_state(source, "downloaded") do
    format_fields = [:video_height, :video_codec, :audio_codec, :max_available_height, :available_video_codecs]

    MediaQuery.new()
    |> select(^(select_fields() ++ format_fields))
    |> where(^dynamic(^MediaQuery.for_source(source) and ^MediaQuery.downloaded()))
  end

  defp generate_base_query_for_state(source, "other") do
    MediaQuery.new()
    |> select(^select_fields())
    |> MediaQuery.require_assoc(:media_profile)
    |> where(
      ^dynamic(
        ^MediaQuery.for_source(source) and
          (not (^MediaQuery.downloaded()) and not (^MediaQuery.pending()))
      )
    )
  end

  defp filtered_base_query(base_query, search_term) do
    base_query
    |> MediaQuery.require_assoc(:media_items_search_index)
    |> where(^MediaQuery.matches_search_term(search_term))
  end

  defp error_type_condition("permanent"), do: MediaQuery.permanent_failure()
  defp error_type_condition("transient"), do: dynamic([mi], not (^MediaQuery.permanent_failure()))
  defp error_type_condition(_), do: dynamic([_mi], true)

  # Selecting only what we need GREATLY speeds up queries on large tables
  defp select_fields do
    [
      :id,
      :uuid,
      :title,
      :uploaded_at,
      :prevent_download,
      :prevent_culling,
      :last_error,
      :error_type,
      :download_prevented_reason,
      :duration_seconds,
      :livestream,
      :short_form_content,
      :availability,
      :media_size_bytes,
      :media_downloaded_at,
      :thumbnail_filepath,
      :unavailable_at,
      :unavailable_reason,
      :culled_at
    ]
  end

  defp build_pagination_attrs(attrs, media_state, queue_base_query) do
    tasks_by_media_item_id = fetch_download_tasks(attrs.records)
    ordered_records = order_records_for_display(attrs.records, tasks_by_media_item_id, media_state)

    attrs
    |> Map.put(:records, ordered_records)
    |> Map.put(:grouped_records, group_records_by_year(ordered_records))
    |> Map.put(:tasks_by_media_item_id, tasks_by_media_item_id)
    |> Map.put(:any_actions?, Enum.any?(ordered_records, &Map.has_key?(tasks_by_media_item_id, &1.id)))
    |> Map.put(:queue_positions, build_queue_positions(queue_base_query, ordered_records, media_state))
  end

  defp group_records_by_year(records) do
    records
    |> Enum.group_by(&uploaded_year(&1.uploaded_at))
    |> Enum.sort_by(fn {year, _records} -> year_sort_key(year) end)
    |> Enum.with_index()
    |> Enum.map(fn {{year, year_records}, index} ->
      %{year: year, records: year_records, open?: index == 0}
    end)
  end

  defp uploaded_year(nil), do: :unknown
  defp uploaded_year(%DateTime{year: year}), do: year

  defp year_sort_key(:unknown), do: {1, 0}
  defp year_sort_key(year), do: {0, -year}

  defp year_label(:unknown), do: "Unknown year"
  defp year_label(year), do: to_string(year)

  defp year_content_id(media_state, year) do
    "media-year-#{media_state}-#{if year == :unknown, do: "unknown", else: year}"
  end

  defp upload_date_label(nil), do: "Unknown"
  defp upload_date_label(%DateTime{} = uploaded_at), do: DateTime.to_date(uploaded_at)

  defp fetch_download_tasks(records) do
    media_item_ids = Enum.map(records, & &1.id)

    if media_item_ids == [] do
      %{}
    else
      from(t in Task,
        join: j in assoc(t, :job),
        where: t.media_item_id in ^media_item_ids,
        where: fragment("? LIKE ?", j.worker, ^"%.MediaDownloadWorker"),
        where: j.state in ^["available", "scheduled", "retryable", "executing"],
        preload: [job: j],
        order_by: [desc: t.inserted_at]
      )
      |> Repo.all()
      |> Enum.reduce(%{}, fn task, acc ->
        Map.put_new(acc, task.media_item_id, task)
      end)
    end
  end

  defp order_records_for_display(records, tasks_by_media_item_id, "pending") do
    Enum.sort_by(records, fn media_item ->
      queue_sort_key(media_item, Map.get(tasks_by_media_item_id, media_item.id))
    end)
  end

  defp order_records_for_display(records, _tasks_by_media_item_id, _media_state), do: records

  defp build_queue_positions(base_query, records, "pending") do
    records
    |> Enum.map(& &1.id)
    |> then(fn record_ids ->
      base_query
      |> active_pending_media_ids_query()
      |> Repo.all()
      |> Enum.with_index(1)
      |> Enum.reduce(%{}, fn {media_item_id, position}, acc ->
        if media_item_id in record_ids, do: Map.put(acc, media_item_id, position), else: acc
      end)
    end)
  end

  defp build_queue_positions(_base_query, _records, _media_state), do: %{}

  defp active_pending_media_ids_query(base_query) do
    latest_task_ids = latest_active_download_task_ids_query()

    from(media_item in exclude(base_query, :select),
      join: latest_task in subquery(latest_task_ids),
      on: latest_task.media_item_id == media_item.id,
      join: task in Task,
      on: task.id == latest_task.task_id,
      join: job in Oban.Job,
      on: job.id == task.job_id,
      order_by: [
        asc: fragment("CASE WHEN ? = 'executing' THEN 0 ELSE 1 END", job.state),
        asc: task.inserted_at,
        desc: media_item.uploaded_at,
        desc: media_item.id
      ],
      select: media_item.id
    )
  end

  defp order_pending_media(base_query) do
    latest_task_ids = latest_active_download_task_ids_query()

    from(media_item in exclude(base_query, :order_by),
      left_join: latest_task in subquery(latest_task_ids),
      on: latest_task.media_item_id == media_item.id,
      left_join: task in Task,
      on: task.id == latest_task.task_id,
      left_join: job in Oban.Job,
      on: job.id == task.job_id,
      order_by: [
        asc:
          fragment(
            "CASE WHEN ? = 'executing' THEN 0 WHEN ? IS NOT NULL THEN 1 ELSE 2 END",
            job.state,
            task.id
          ),
        asc: fragment("CASE WHEN ? IS NULL THEN 1 ELSE 0 END", task.inserted_at),
        asc: task.inserted_at,
        desc: media_item.uploaded_at,
        desc: media_item.id
      ]
    )
  end

  defp latest_active_download_task_ids_query do
    from(task in Task,
      join: job in assoc(task, :job),
      where: fragment("? LIKE ?", job.worker, ^"%.MediaDownloadWorker"),
      where: job.state in ^["available", "scheduled", "retryable", "executing"],
      where: not is_nil(task.media_item_id),
      group_by: task.media_item_id,
      select: %{media_item_id: task.media_item_id, task_id: max(task.id)}
    )
  end

  defp queue_sort_key(media_item, %Task{job: %{state: "executing"}, inserted_at: inserted_at}) do
    {0, sort_datetime_asc_key(inserted_at || media_item.uploaded_at), media_item.id}
  end

  defp queue_sort_key(media_item, %Task{inserted_at: inserted_at}) do
    {1, sort_datetime_asc_key(inserted_at || media_item.uploaded_at), media_item.id}
  end

  defp queue_sort_key(media_item, nil) do
    {2, sort_datetime_desc_key(media_item.uploaded_at), media_item.id}
  end

  defp sort_datetime_asc_key(%DateTime{} = datetime), do: DateTime.to_unix(datetime, :second)
  defp sort_datetime_asc_key(_datetime), do: 9_999_999_999
  defp sort_datetime_desc_key(%DateTime{} = datetime), do: -DateTime.to_unix(datetime, :second)
  defp sort_datetime_desc_key(_datetime), do: 0

  defp size_or_progress_label(media_item, nil) do
    case media_item.media_size_bytes do
      nil -> "Unknown"
      size -> readable_byte_size(size)
    end
  end

  defp size_or_progress_label(_media_item, task) do
    downloaded_bytes = task.progress_downloaded_bytes
    total_bytes = task.progress_total_bytes
    speed_bytes = task.progress_speed_bytes_per_second

    cond do
      total_bytes && downloaded_bytes ->
        remaining_bytes = max(total_bytes - downloaded_bytes, 0)

        "#{readable_byte_size(downloaded_bytes)} / #{readable_byte_size(total_bytes)} (#{readable_byte_size(remaining_bytes)} left)"
        |> maybe_append_speed(speed_bytes)

      total_bytes ->
        readable_byte_size(total_bytes)
        |> maybe_append_speed(speed_bytes)

      downloaded_bytes ->
        "#{readable_byte_size(downloaded_bytes)} downloaded"
        |> maybe_append_speed(speed_bytes)

      true ->
        waiting_size_label(task.progress_status)
        |> maybe_append_speed(speed_bytes)
    end
  end

  defp waiting_size_label("Queued"), do: "Queued"
  defp waiting_size_label("Prechecking media"), do: "Prechecking media"
  defp waiting_size_label("Waiting for transfer to start"), do: "Waiting for transfer to start"
  defp waiting_size_label("Downloading without known total"), do: "Downloading without known total"
  defp waiting_size_label(nil), do: "Queued"
  defp waiting_size_label(status), do: status

  defp readable_byte_size(bytes) do
    {num, suffix} = NumberUtils.human_byte_size(bytes, precision: 1)
    "#{num} #{suffix}"
  end

  defp maybe_append_speed(text, nil), do: text
  defp maybe_append_speed(text, speed_bytes), do: "#{text} at #{readable_byte_size(speed_bytes)}/s"

  attr :media_item, :map, required: true
  attr :task, :any, default: nil

  defp progress_details(assigns) do
    ~H"""
    <div :if={is_nil(@task)} class="text-theme-on-surface">
      {size_or_progress_label(@media_item, nil)}
    </div>

    <div :if={!is_nil(@task)} class="w-40 max-w-full space-y-2 break-words">
      <div class="text-right text-theme-on-surface">{size_or_progress_label(@media_item, @task)}</div>

      <div class="h-2 overflow-hidden rounded-full bg-theme-surface-4">
        <div
          class="h-full rounded-full bg-theme-primary transition-all duration-300"
          style={"width: #{progress_percent(@task)}%"}
        >
        </div>
      </div>
    </div>
    """
  end

  defp progress_percent(task) do
    task.progress_percent
    |> Kernel.||(0.0)
    |> max(0.0)
    |> min(100.0)
    |> trunc()
  end

  attr :availability, :any, default: nil

  defp availability_badge(assigns) do
    {label, class} = availability_presentation(assigns.availability)
    assigns = assign(assigns, label: label, class: class)

    ~H"""
    <span class={["inline-flex whitespace-nowrap rounded-full px-2.5 py-1 text-xs font-medium", @class]}>
      {@label}
    </span>
    """
  end

  defp availability_presentation(:public), do: {"Public", "theme-badge-success"}
  defp availability_presentation("public"), do: availability_presentation(:public)
  defp availability_presentation(:unlisted), do: {"Unlisted", "theme-badge-success"}
  defp availability_presentation("unlisted"), do: availability_presentation(:unlisted)

  defp availability_presentation(:subscriber_only), do: {"Members-only", "theme-badge-warning"}
  defp availability_presentation("subscriber_only"), do: availability_presentation(:subscriber_only)
  defp availability_presentation(:premium_only), do: {"Premium-only", "theme-badge-warning"}
  defp availability_presentation("premium_only"), do: availability_presentation(:premium_only)
  defp availability_presentation(:needs_auth), do: {"Needs authentication", "theme-badge-warning"}
  defp availability_presentation("needs_auth"), do: availability_presentation(:needs_auth)

  defp availability_presentation(:private), do: {"Private", "theme-danger-panel"}
  defp availability_presentation("private"), do: availability_presentation(:private)
  defp availability_presentation(_unknown), do: {"Unknown", "bg-theme-surface-3 text-theme-on-surface-muted"}

  attr :media_item, :map, required: true
  attr :tooltip_position, :string, default: "top"
  attr :class, :string, default: ""

  defp media_delete_button(assigns) do
    ~H"""
    <.icon_button
      icon_name="hero-trash"
      tooltip="Delete"
      tooltip_position={@tooltip_position}
      icon_class="h-5 w-5 text-theme-error"
      size="compact"
      class={@class}
      aria-label={"Delete #{@media_item.title}"}
      phx-click={JS.push("confirm_delete_media", value: %{id: @media_item.id}) |> show_modal("delete-media-modal")}
    />
    """
  end

  attr :media_item, :any, default: nil

  defp media_delete_dialog(assigns) do
    ~H"""
    <.modal id="delete-media-modal" compact on_cancel={JS.push("cancel_delete_media")}>
      <h3 id="delete-media-modal-title" class="break-words pr-8 text-lg font-semibold text-theme-on-surface">
        {if @media_item, do: "Delete files for #{@media_item.title}?", else: "Delete files?"}
      </h3>
      <p id="delete-media-modal-description" class="mt-2 text-sm text-theme-on-surface-muted">
        This deletes the downloaded video and its related files from disk. If this source downloads automatically,
        the video downloads again on its next check. Delete Files and Ignore keeps it from downloading again.
        Deleted files can't be recovered.
      </p>
      <div class="mt-5 flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
        <.button
          type="button"
          variant="outline"
          size="compact"
          phx-click={JS.exec("data-cancel", to: "#delete-media-modal")}
        >
          Cancel
        </.button>
        <.button
          id="delete-media-files"
          type="button"
          variant="danger"
          size="compact"
          disabled={is_nil(@media_item)}
          phx-click={delete_media_js(@media_item, false)}
        >
          Delete Files
        </.button>
        <.button
          id="delete-media-files-and-ignore"
          type="button"
          variant="danger-solid"
          size="compact"
          disabled={is_nil(@media_item)}
          phx-click={delete_media_js(@media_item, true)}
        >
          Delete Files and Ignore
        </.button>
      </div>
    </.modal>
    """
  end

  defp delete_media_js(nil, _prevent_download), do: %JS{}

  defp delete_media_js(media_item, prevent_download) do
    JS.push("delete_media", value: %{id: media_item.id, prevent_download: to_string(prevent_download)})
    |> hide_modal("delete-media-modal")
  end

  defp source_media_item(socket, id) do
    Repo.get_by(MediaItem, id: id, source_id: socket.assigns.source.id)
  end

  defp delete_feedback({:ok, _media_item}, media_item, true),
    do: delete_toast(:info, "Deleted the files for #{media_item.title}. It won't be downloaded again.")

  defp delete_feedback({:ok, _media_item}, media_item, false),
    do: delete_toast(:info, "Deleted the files for #{media_item.title}.")

  defp delete_feedback({:error, :watch_hold}, _media_item, _prevent_download) do
    delete_toast(
      :error,
      "Watch protection prevents deletion of the current files. Review the saved original and watch protection settings before trying again."
    )
  end

  defp delete_feedback({:error, reason}, media_item, _prevent_download) do
    Logger.warning("Media file deletion failed for item ##{media_item.id}: #{inspect(reason)}")

    delete_toast(
      :error,
      "Some files could not be deleted. Check filesystem permissions and storage, then retry. The media record was kept."
    )
  end

  # A fresh id makes each deletion show a new toast, even after an earlier one faded.
  defp delete_toast(kind, message), do: %{id: System.unique_integer([:positive]), kind: kind, message: message}

  attr :toast, :map, default: nil

  defp delete_toast(assigns) do
    ~H"""
    <div :if={@toast} class="theme-toast-stack">
      <.flash
        id={"delete-toast-#{@toast.id}"}
        kind={@toast.kind}
        title={if @toast.kind == :error, do: "Something went wrong", else: "Done"}
      >
        {@toast.message}
      </.flash>
    </div>
    """
  end

  attr :error_type, :any, default: nil

  defp failure_badge(assigns) do
    {label, class} = failure_presentation(assigns.error_type)
    assigns = assign(assigns, label: label, class: class)

    ~H"""
    <span class={["inline-flex whitespace-nowrap rounded-full px-2.5 py-1 text-xs font-medium", @class]}>
      {@label}
    </span>
    """
  end

  defp failure_presentation(:transient), do: {"Transient failure", "theme-badge-warning"}
  defp failure_presentation(:permanent), do: {"Permanent failure", "theme-danger-panel"}
  defp failure_presentation(_unknown), do: {"Failure", "theme-danger-panel"}

  defp update_task_progress(tasks_by_media_item_id, records, %{media_item_id: media_item_id} = payload)
       when is_integer(media_item_id) do
    if Enum.any?(records, &(&1.id == media_item_id)) do
      task = Map.get(tasks_by_media_item_id, media_item_id, %Task{id: payload[:task_id], job_id: payload.job_id})
      Map.put(tasks_by_media_item_id, media_item_id, struct(task, Map.take(payload, progress_fields())))
    else
      tasks_by_media_item_id
    end
  end

  defp update_task_progress(tasks_by_media_item_id, _records, _payload), do: tasks_by_media_item_id

  defp refresh_required?(assigns, payload) do
    payload[:source_id] == assigns.source.id ||
      Enum.any?(assigns.records, &(&1.id == payload[:media_item_id]))
  end

  defp progress_fields do
    [
      :id,
      :job_id,
      :media_item_id,
      :progress_percent,
      :progress_status,
      :progress_downloaded_bytes,
      :progress_total_bytes,
      :progress_eta_seconds,
      :progress_speed_bytes_per_second,
      :progress_updated_at
    ]
  end

  # Explains why a media item is in the "Other" tab (neither downloaded nor pending).
  defp media_status(_media_item, %Task{job: %{state: "executing", args: %{"force" => true}}}) do
    %{
      label: "Downloading (forced)",
      icon: "hero-arrow-down-tray",
      class: "theme-status-info",
      tooltip: "A forced download is running"
    }
  end

  defp media_status(media_item, _task), do: media_status(media_item)

  # Order matters: a retention-culled item has both `culled_at` and `prevent_download`
  # set, so `culled_at` must be checked before `prevent_download`.
  defp media_status(%{unavailable_at: at, unavailable_reason: reason}) when not is_nil(at) do
    tooltip = if reason, do: "Skipped: #{reason}", else: "Skipped: members-only, private, or removed"
    %{label: "Unavailable", icon: "hero-no-symbol", class: "theme-status-warning", tooltip: tooltip}
  end

  defp media_status(%{culled_at: at, prevent_download: prevent_download}) when not is_nil(at) do
    tooltip =
      if prevent_download do
        "Downloaded, then deleted after its retention period. It won't be re-downloaded"
      else
        "Downloaded, then deleted because it's before the source's cutoff date. It may be re-downloaded if the cutoff changes"
      end

    %{label: "Removed", icon: "hero-trash", class: "text-slate-300", tooltip: tooltip}
  end

  defp media_status(%{download_prevented_reason: :policy}) do
    %{
      label: "Blocked by policy",
      icon: "hero-shield-exclamation",
      class: "theme-status-warning",
      tooltip: "Blocked by the source availability policy"
    }
  end

  defp media_status(%{download_prevented_reason: :error}) do
    %{
      label: "Permanent failure",
      icon: "hero-exclamation-triangle",
      class: "theme-status-error",
      tooltip: "Download failed permanently; use Force Retry to try again"
    }
  end

  defp media_status(%{prevent_download: true}) do
    %{
      label: "Ignored",
      icon: "hero-eye-slash",
      class: "text-slate-300",
      tooltip: "Manually marked to not download"
    }
  end

  defp media_status(_media_item) do
    %{
      label: "Filtered Out",
      icon: "hero-funnel",
      class: "text-slate-300",
      tooltip: "Excluded by this source's profile rules (duration, format, title, or cutoff date)"
    }
  end
end
