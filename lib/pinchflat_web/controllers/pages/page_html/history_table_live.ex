defmodule Pinchflat.Pages.HistoryTableLive do
  use PinchflatWeb, :live_view
  use Pinchflat.Media.MediaQuery
  import Ecto.Query, warn: false
  import PinchflatWeb.Helpers.SortingHelpers
  import PinchflatWeb.CustomComponents.DatePicker, only: [date_picker: 1]

  alias Pinchflat.Downloading.DownloadingHelpers
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Media
  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source
  alias Pinchflat.Tasks
  alias Pinchflat.Tasks.Task
  alias Pinchflat.Utils.NumberUtils
  alias PinchflatWeb.CustomComponents.TextComponents
  alias PinchflatWeb.Helpers.JobActionHelpers
  alias PinchflatWeb.Helpers.MediaCleanupHelpers

  @limit System.get_env("PAGINATION_HISTORY_LIMIT", System.get_env("PAGINATION_LIMIT", "10")) |> String.to_integer()
  @sort_fields %{
    "uploaded_at" => :uploaded_at,
    "inserted_at" => :inserted_at,
    "media_downloaded_at" => :media_downloaded_at,
    "exclusion_reason" => :exclusion_reason
  }
  # The list view sorts by its column headers; grids and phone cards have no headers, so they use this menu.
  @sort_choices [
    {"Recently indexed", "inserted_at:desc"},
    {"Oldest indexed", "inserted_at:asc"},
    {"Newest uploads", "uploaded_at:desc"},
    {"Oldest uploads", "uploaded_at:asc"},
    {"Recently downloaded", "media_downloaded_at:desc"},
    {"Oldest downloads", "media_downloaded_at:asc"}
  ]
  @error_type_filters %{"all" => nil, "transient" => :transient, "permanent" => :permanent}

  def render(%{records: []} = assigns) do
    ~H"""
    <.layout_listener media_state={@media_state} />
    <.action_feedback feedback={@action_feedback} />
    <.latest_controls
      :if={@media_state == "latest"}
      grouping={@grouping}
      view_mode={@view_mode}
      sort_key={@sort_key}
      sort_direction={@sort_direction}
      time_range={@time_range}
    />
    <div class="mb-4 flex flex-wrap items-center gap-3">
      <.icon_button icon_name="hero-arrow-path" class="h-10 w-10" phx-click="reload_page" tooltip="Refresh" />
      <p class="ml-2">
        {cond do
          @media_state != "latest" -> "Nothing Here!"
          @time_range.range == "day" -> "Nothing was indexed in the past 24 hours."
          true -> "No media indexed in this time frame."
        end}
      </p>
    </div>
    <div :if={@media_state == "latest" and @time_range.range == "day"} class="flex flex-wrap gap-2">
      <.button href={~p"/?#{[tab: "latest", range: "week"]}"} variant="secondary" size="compact">
        Show past 7 days
      </.button>
      <.button href={~p"/?tab=downloaded"} variant="secondary" size="compact">View downloaded</.button>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div>
      <.layout_listener media_state={@media_state} />
      <.action_feedback feedback={@action_feedback} />
      <.latest_controls
        :if={@media_state == "latest"}
        grouping={@grouping}
        view_mode={@view_mode}
        sort_key={@sort_key}
        sort_direction={@sort_direction}
        time_range={@time_range}
      />
      <p :if={@media_state == "excluded"} id="excluded-explanation" class="mb-4 text-sm text-theme-on-surface-muted">
        Excluded items stay indexed. The reason shows the first rule that blocks an automatic download.
        Change the source or profile settings, or try downloading the item manually.
      </p>
      <span class="mb-4 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <span class="flex items-center">
          <.icon_button icon_name="hero-arrow-path" class="h-10 w-10" phx-click="reload_page" tooltip="Refresh" />
          <span class="ml-2">
            Showing <.localized_number number={length(@records)} /> of <.localized_number number={@total_record_count} />
          </span>
        </span>

        <.button
          :if={@media_state == "excluded"}
          id="sort-exclusion-reason"
          type="button"
          variant="secondary"
          phx-click="sort_update"
          phx-value-sort_key="exclusion_reason"
          class={@view_mode == "list" && "md:hidden"}
          aria-pressed={to_string(@sort_key == :exclusion_reason)}
        >
          {exclusion_sort_label(@sort_key, @sort_direction)}
        </.button>

        <div :if={@media_state == "failed"} class="flex flex-col gap-3 sm:flex-row sm:flex-wrap sm:items-center">
          <.failed_retry_controls
            transient_failure_count={@transient_failure_count}
            permanent_failure_count={@permanent_failure_count}
          />

          <form id="history-error-type-filter" phx-change="filter_error_type">
            <.input
              type="select"
              id="history-error-type"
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
        </div>
      </span>

      <div class="space-y-6">
        <section :for={group <- record_groups(@records, @grouping)} data-source-id={group.source && group.source.id}>
          <h3 :if={group.source} class="mb-3 text-lg font-medium text-theme-on-surface">
            <.subtle_link href={~p"/sources/#{group.source.id}"}>{group.source.custom_name}</.subtle_link>
          </h3>

          <.history_records
            records={group.records}
            media_state={@media_state}
            view_mode={@view_mode}
            sort_key={@sort_key}
            sort_direction={@sort_direction}
            tasks_by_media_item_id={@tasks_by_media_item_id}
          />
        </section>
      </div>

      <section class="flex justify-center mt-5">
        <.live_pagination_controls page_number={@page} total_pages={@total_pages} />
      </section>
    </div>
    """
  end

  defp sort_choices, do: @sort_choices

  attr :media_state, :string, required: true

  # The home page's List/Grid switch sits outside this LiveView, beside the tabs, and announces its choice here.
  defp layout_listener(assigns) do
    ~H"""
    <div id={"history-layout-#{@media_state}"} phx-hook="LayoutListener" data-event="history-layout" hidden></div>
    """
  end

  defp sort_value(sort_key, sort_direction), do: "#{sort_key}:#{sort_direction}"

  defp sort_label(sort_key, sort_direction) do
    value = sort_value(sort_key, sort_direction)
    Enum.find_value(@sort_choices, "Recently indexed", fn {label, choice} -> choice == value && label end)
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
        data-confirm="Retry all transiently failed downloads? They go to the back of the queue."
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

  attr :records, :list, required: true
  attr :media_state, :string, required: true
  attr :view_mode, :string, required: true
  attr :sort_key, :any, required: true
  attr :sort_direction, :atom, required: true
  attr :tasks_by_media_item_id, :map, required: true

  defp history_records(assigns) do
    assigns =
      assign(
        assigns,
        :any_actions?,
        Enum.any?(assigns.records, &Map.has_key?(assigns.tasks_by_media_item_id, &1.id))
      )

    ~H"""
    <div class={
      cond do
        @view_mode == "grid" -> "grid grid-cols-1 gap-4 md:grid-cols-2 xl:grid-cols-3"
        true -> "space-y-4 md:hidden"
      end
    }>
      <article :for={media_item <- @records} class="theme-surface-accent space-y-4 rounded-m3-lg p-4">
        <.media_thumbnail media_item={media_item} size="card" />

        <div class="flex flex-col gap-3">
          <div class="min-w-0 flex-1 space-y-2">
            <div class="flex flex-wrap items-start gap-2">
              <.failure_badge :if={@media_state == "failed"} error_type={media_item.error_type} />
              <div class="w-full min-w-0">
                <.subtle_link href={~p"/sources/#{media_item.source_id}/media/#{media_item.id}"}>
                  <span class="block whitespace-normal break-words font-medium text-theme-on-surface">
                    {media_item.title}
                  </span>
                </.subtle_link>
              </div>
            </div>

            <.subtle_link href={~p"/sources/#{media_item.source_id}"}>
              <span class="text-sm text-theme-on-surface-muted">{media_item.source.custom_name}</span>
            </.subtle_link>
            <.exclusion_reason :if={@media_state == "excluded"} item={media_item} labelled />
            <.media_status
              :if={@media_state == "latest"}
              media_item={media_item}
              task={Map.get(@tasks_by_media_item_id, media_item.id)}
            />
          </div>

          <div class="flex shrink-0 items-center gap-2">
            <.icon_button
              :if={is_nil(media_item.media_downloaded_at) and @media_state != "failed"}
              icon_name="hero-arrow-down-tray"
              class="h-10 w-10"
              phx-click="force_download"
              phx-value-media-id={media_item.id}
              data-confirm={MediaCleanupHelpers.download_confirmation(media_item, media_item.source)}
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
                MediaCleanupHelpers.download_confirmation(media_item, media_item.source, "Retry this download now?")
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
                  media_item.source,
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
              data-confirm="Are you sure you want to stop this download?"
              tooltip="Stop Download"
              tooltip_position="bottom-left"
            />
          </div>
        </div>

        <.download_failure
          :if={media_item.last_error}
          media_item={media_item}
          task={Map.get(@tasks_by_media_item_id, media_item.id)}
        />
        <dl class="grid grid-cols-1 gap-3 text-sm">
          <div class="flex items-start justify-between gap-3">
            <dt class="text-theme-on-surface-muted">Upload Date</dt>

            <dd class="min-w-0 break-words text-right text-theme-on-surface">{DateTime.to_date(media_item.uploaded_at)}</dd>
          </div>

          <div :if={@media_state != "excluded"} class="flex items-start justify-between gap-3">
            <dt class="text-theme-on-surface-muted">Size / Progress</dt>

            <dd class="min-w-0 max-w-[65%] break-words text-right text-theme-on-surface">
              <.progress_details media_item={media_item} task={Map.get(@tasks_by_media_item_id, media_item.id)} />
            </dd>
          </div>

          <div class="flex items-start justify-between gap-3">
            <dt class="text-theme-on-surface-muted">Indexed At</dt>

            <dd class="min-w-0 break-words text-right text-theme-on-surface">{format_datetime(media_item.inserted_at)}</dd>
          </div>

          <div class="flex items-start justify-between gap-3">
            <dt class="text-theme-on-surface-muted">Downloaded At</dt>

            <dd class="min-w-0 break-words text-right text-theme-on-surface">
              {format_datetime(media_item.media_downloaded_at)}
            </dd>
          </div>
        </dl>
      </article>
    </div>

    <div :if={@view_mode == "list"} class="hidden md:block">
      <div class="max-w-full overflow-visible">
        <div class="overflow-x-auto overflow-y-hidden">
          <.table rows={@records} sort_key={@sort_key} sort_direction={@sort_direction}>
            <:col :let={media_item} label="Title" class="max-w-sm">
              <div class="flex items-start gap-3">
                <.media_thumbnail media_item={media_item} size="row" />

                <section class="flex min-h-16 min-w-0 flex-1 flex-col justify-center gap-2">
                  <div class="flex items-center gap-2">
                    <.failure_badge :if={@media_state == "failed"} error_type={media_item.error_type} />
                    <.icon_button
                      :if={is_nil(media_item.media_downloaded_at) and @media_state != "failed"}
                      icon_name="hero-arrow-down-tray"
                      class="h-10 w-10"
                      phx-click="force_download"
                      phx-value-media-id={media_item.id}
                      data-confirm={MediaCleanupHelpers.download_confirmation(media_item, media_item.source)}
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
                        MediaCleanupHelpers.download_confirmation(media_item, media_item.source, "Retry this download now?")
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
                          media_item.source,
                          "Force a retry of this permanent failure?"
                        )
                      }
                      tooltip="Force Retry"
                      tooltip_position="bottom-left"
                    />
                    <div class="min-w-0">
                      <.subtle_link href={~p"/sources/#{media_item.source_id}/media/#{media_item.id}"}>
                        <span class="block whitespace-normal break-words">{media_item.title}</span>
                      </.subtle_link>

                      <.subtle_link :if={@media_state == "excluded"} href={~p"/sources/#{media_item.source_id}"}>
                        <span class="block break-words text-sm text-theme-on-surface-muted">
                          {media_item.source.custom_name}
                        </span>
                      </.subtle_link>
                    </div>
                  </div>

                  <.download_failure
                    :if={media_item.last_error}
                    media_item={media_item}
                    task={Map.get(@tasks_by_media_item_id, media_item.id)}
                  />
                </section>
              </div>
            </:col>

            <:col :let={media_item} :if={@media_state == "latest"} label="Status">
              <.media_status media_item={media_item} task={Map.get(@tasks_by_media_item_id, media_item.id)} />
            </:col>

            <:col
              :let={media_item}
              :if={@media_state == "excluded"}
              label="Exclusion Reason"
              sort_key="exclusion_reason"
              class="min-w-48 max-w-xs"
            >
              <.exclusion_reason item={media_item} />
            </:col>

            <:col :let={media_item} label="Upload Date" sort_key="uploaded_at">
              {DateTime.to_date(media_item.uploaded_at)}
            </:col>

            <:col :let={media_item} :if={@media_state != "excluded"} label="Size / Progress">
              <.progress_details media_item={media_item} task={Map.get(@tasks_by_media_item_id, media_item.id)} />
            </:col>

            <:col :let={media_item} label="Indexed At" sort_key="inserted_at">
              {format_datetime(media_item.inserted_at)}
            </:col>

            <:col :let={media_item} :if={@media_state != "excluded"} label="Downloaded At" sort_key="media_downloaded_at">
              {format_datetime(media_item.media_downloaded_at)}
            </:col>

            <:col :let={media_item} :if={@media_state != "excluded"} label="Source" class="max-w-sm">
              <.subtle_link href={~p"/sources/#{media_item.source_id}"}>
                <span class="block whitespace-normal break-words">{media_item.source.custom_name}</span>
              </.subtle_link>
            </:col>

            <:col :let={media_item} :if={@any_actions?} label="Action">
              <.icon_button
                :if={Map.has_key?(@tasks_by_media_item_id, media_item.id)}
                icon_name="hero-stop-solid"
                variant="danger"
                class="h-10 w-10"
                phx-click="stop_download"
                phx-value-task-id={Map.fetch!(@tasks_by_media_item_id, media_item.id).id}
                data-confirm="Are you sure you want to stop this download?"
                tooltip="Stop Download"
                tooltip_position="bottom-left"
              />
              <span :if={!Map.has_key?(@tasks_by_media_item_id, media_item.id)} class="text-theme-on-surface-muted">
                -
              </span>
            </:col>
          </.table>
        </div>
      </div>
    </div>
    """
  end

  attr :grouping, :string, required: true
  attr :time_range, :map, required: true
  attr :view_mode, :string, required: true
  attr :sort_key, :atom, required: true
  attr :sort_direction, :atom, required: true

  defp latest_controls(assigns) do
    ~H"""
    <div id="latest-toolbar">
      <div
        id="latest-mobile-controls"
        class="theme-surface-accent mb-4 space-y-3 rounded-m3-lg border border-theme-outline p-3 sm:hidden"
      >
        <form action={~p"/"} method="get">
          <input type="hidden" name="tab" value="latest" />
          <input type="hidden" name="from" value={@time_range.from} /><input type="hidden" name="to" value={@time_range.to} />
          <div class="flex gap-1 rounded-m3-sm border border-theme-outline p-1" role="group" aria-label="Indexed time frame">
            <button
              :for={{value, label} <- [{"day", "1 day"}, {"week", "7 days"}]}
              type="submit"
              name="range"
              value={value}
              aria-pressed={to_string(@time_range.range == value)}
              class={[
                "theme-filter-button min-w-0 flex-1 justify-center whitespace-nowrap rounded-m3-xs px-1!",
                if(@time_range.range == value,
                  do: "bg-theme-primary text-theme-on-primary",
                  else: "text-theme-on-surface-muted"
                )
              ]}
            >{label}</button>
            <button
              type="button"
              class={[
                "theme-filter-button min-w-0 flex-1 justify-center whitespace-nowrap rounded-m3-xs px-1!",
                if(@time_range.range == "custom",
                  do: "bg-theme-primary text-theme-on-primary",
                  else: "text-theme-on-surface-muted"
                )
              ]}
              aria-pressed={to_string(@time_range.range == "custom")}
              aria-haspopup="dialog"
              aria-controls="latest-filter-sheet"
              phx-click={JS.dispatch("open-dialog", to: "#latest-filter-sheet", detail: %{custom: true})}
            >Custom</button>
          </div>
        </form>

        <.button
          type="button"
          variant="outline"
          aria-haspopup="dialog"
          aria-controls="latest-filter-sheet"
          phx-click={JS.dispatch("open-dialog", to: "#latest-filter-sheet")}
        >
          <.icon name="hero-adjustments-horizontal" class="mr-2 h-4 w-4" /> Filters
        </.button>

        <p id="latest-mobile-summary" class="text-xs text-theme-on-surface-muted" aria-live="polite">
          {if @grouping == "source", do: "By source", else: "Latest first"} · {sort_label(@sort_key, @sort_direction)}
        </p>

        <p :if={@time_range.range == "custom"} class="text-xs text-theme-on-surface-muted">
          {@time_range.from} – {@time_range.to}
        </p>

        <p :if={@time_range.error} role="alert" class="theme-status-error text-sm">{@time_range.error}</p>
      </div>

      <div id="latest-desktop-controls" class="hidden sm:block mb-4 space-y-3 border-b border-theme-outline/70 pb-4">
        <div class="flex flex-wrap items-end gap-3">
          <.view_choices
            label="Latest grouping"
            event="grouping_change"
            value_name="grouping"
            selected={@grouping}
            choices={[{"latest", "Latest", "hero-clock"}, {"source", "By source", "hero-rectangle-stack"}]}
          />

          <form action={~p"/"} method="get" class="shrink-0">
            <input type="hidden" name="tab" value="latest" /> <input type="hidden" name="from" value={@time_range.from} />
            <input type="hidden" name="to" value={@time_range.to} />
            <div
              class="inline-flex items-center gap-1 rounded-m3-sm border border-theme-outline bg-theme-surface p-1"
              role="group"
              aria-label="Indexed time frame"
            >
              <button
                :for={{value, label} <- [{"day", "1 day"}, {"week", "7 days"}, {"custom", "Custom"}]}
                type="submit"
                name="range"
                value={value}
                aria-pressed={to_string(@time_range.range == value)}
                class={[
                  "inline-flex min-h-11 items-center rounded-m3-xs px-3 py-2 text-sm font-medium transition focus:outline-none focus-visible:ring-2 focus-visible:ring-theme-primary/70 lg:px-2 2xl:px-3",
                  if(@time_range.range == value,
                    do: "bg-theme-primary text-theme-on-primary",
                    else: "text-theme-on-surface-muted hover:bg-theme-surface-2 hover:text-theme-on-surface"
                  )
                ]}
              >{label}</button>
            </div>
          </form>

          <form
            :if={@time_range.range == "custom"}
            id="latest-custom-range"
            action={~p"/"}
            method="get"
            class="grid w-full grid-cols-2 items-end gap-3 sm:w-auto sm:flex"
          >
            <input type="hidden" name="tab" value="latest" /> <input type="hidden" name="range" value="custom" />
            <div class="min-w-0 sm:w-36">
              <.date_picker
                id="latest-from"
                name="from"
                label="From"
                value={@time_range.from}
                timezone={@time_range.timezone}
              />
            </div>

            <div class="min-w-0 sm:w-36">
              <.date_picker id="latest-to" name="to" label="To" value={@time_range.to} timezone={@time_range.timezone} />
            </div>
            <.button type="submit" variant="primary">Apply</.button>
            <p :if={@time_range.error} role="alert" class="theme-status-error col-span-2 w-full text-sm">
              {@time_range.error}
            </p>
          </form>

          <form
            id="latest-sort"
            phx-change="latest_sort"
            class={["w-full sm:ml-auto sm:w-56", @view_mode == "list" && "md:hidden"]}
          >
            <.input
              type="select"
              id="latest-sort-choice"
              name="sort"
              label="Sort"
              align="right"
              value={sort_value(@sort_key, @sort_direction)}
              options={sort_choices()}
              inputclass="min-h-11 gap-2! px-3! py-2 text-sm"
            />
          </form>
        </div>

        <div class="flex flex-wrap gap-x-3 gap-y-1">
          <p :if={@time_range.range != "custom"} class="text-xs text-theme-on-surface-muted">
            {if @time_range.range == "day", do: "Indexed in the past 24 hours.", else: "Indexed in the past 7 days."}
          </p>

          <p :if={@grouping == "source"} class="w-full text-xs text-theme-on-surface-muted">
            Sources are ordered by their latest indexed item. The date sort applies within each source.
          </p>
        </div>
      </div>

      <dialog
        id="latest-filter-sheet"
        phx-hook="ResponsiveDialog"
        class="theme-bottom-sheet"
        aria-labelledby="latest-filter-title"
      >
        <div class="flex items-center justify-between gap-3">
          <h2 id="latest-filter-title" class="text-lg font-semibold">Filter &amp; sort</h2>

          <.button
            type="button"
            variant="outline"
            phx-click={JS.dispatch("close-dialog", to: "#latest-filter-sheet")}
            aria-label="Close filters"
          >
            <.icon name="hero-x-mark" class="h-4 w-4" />
          </.button>
        </div>

        <div class="mt-4 space-y-4">
          <div>
            <p class="mb-1 text-sm font-medium text-theme-on-surface-muted">Group media</p>

            <.view_choices
              label="Latest grouping"
              event="grouping_change"
              value_name="grouping"
              selected={@grouping}
              choices={[{"latest", "Latest", "hero-clock"}, {"source", "By source", "hero-rectangle-stack"}]}
            />
            <p :if={@grouping == "source"} class="mt-2 text-xs text-theme-on-surface-muted">
              Sources are ordered by their latest indexed item. Sorting applies within each source.
            </p>
          </div>

          <form id="latest-mobile-sort" phx-change="latest_sort">
            <.input
              type="select"
              id="latest-mobile-sort-choice"
              name="sort"
              label="Sort"
              value={sort_value(@sort_key, @sort_direction)}
              options={sort_choices()}
              inputclass="min-h-11 gap-2! px-3! py-2 text-sm"
            />
          </form>

          <details id="latest-mobile-dates" open={@time_range.range == "custom"}>
            <summary class="theme-filter-button cursor-pointer rounded-m3-sm">Custom date range</summary>

            <form
              id="latest-mobile-custom-range"
              action={~p"/"}
              method="get"
              class="grid w-full grid-cols-1 items-end gap-3"
            >
              <input type="hidden" name="tab" value="latest" /> <input type="hidden" name="range" value="custom" />
              <div class="min-w-0">
                <.date_picker
                  id="latest-mobile-from"
                  name="from"
                  label="From"
                  value={@time_range.from}
                  timezone={@time_range.timezone}
                />
              </div>

              <div class="min-w-0">
                <.date_picker
                  id="latest-mobile-to"
                  name="to"
                  label="To"
                  value={@time_range.to}
                  timezone={@time_range.timezone}
                />
              </div>
              <.button type="submit" variant="primary" class="w-full">Apply date range</.button>
              <p :if={@time_range.error} role="alert" class="theme-status-error w-full text-sm">
                {@time_range.error}
              </p>
            </form>

            <p class="mt-2 text-xs text-theme-on-surface-muted">
              Dates use {@time_range.timezone}. Both dates are included.
            </p>
          </details>

          <.button
            type="button"
            variant="primary"
            class="w-full"
            phx-click={JS.dispatch("close-dialog", to: "#latest-filter-sheet")}
          >Done</.button>
        </div>
      </dialog>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :event, :string, required: true
  attr :value_name, :string, required: true
  attr :selected, :string, required: true
  attr :choices, :list, required: true

  defp view_choices(assigns) do
    ~H"""
    <div
      class="inline-flex items-center gap-1 rounded-m3-sm border border-theme-outline bg-theme-surface p-1"
      role="group"
      aria-label={@label}
    >
      <button
        :for={{value, label, icon} <- @choices}
        type="button"
        class={[
          "inline-flex min-h-11 min-w-11 items-center justify-center gap-2 rounded-m3-xs px-3 py-2 text-sm font-medium transition focus:outline-none focus-visible:ring-2 focus-visible:ring-theme-primary/70 lg:px-2 2xl:px-3",
          if(value == @selected,
            do: "bg-theme-primary text-theme-on-primary",
            else: "text-theme-on-surface-muted hover:bg-theme-surface-2 hover:text-theme-on-surface"
          )
        ]}
        phx-click={@event}
        {[{"phx-value-#{@value_name}", value}]}
        aria-pressed={to_string(value == @selected)}
        aria-label={label}
        title={label}
      >
        <.icon name={icon} class="h-4 w-4" aria-hidden="true" />
        <span class="lg:hidden 2xl:inline">{label}</span>
      </button>
    </div>
    """
  end

  defp record_groups(records, "source") do
    records
    |> Enum.chunk_by(& &1.source_id)
    |> Enum.map(fn items -> %{source: hd(items).source, records: items} end)
  end

  defp record_groups(records, _grouping), do: [%{source: nil, records: records}]

  def mount(_params, session, socket) do
    PinchflatWeb.Endpoint.subscribe("job:state")
    PinchflatWeb.Endpoint.subscribe("job:progress")

    page = 1
    media_state = session["media_state"]
    error_type_filter = "all"
    sort_key = if media_state == "latest", do: :inserted_at
    sort_direction = :desc
    base_query = generate_base_query(media_state, error_type_filter)
    time_range = normalize_time_range(session["latest_range"] || %{})
    base_query = if media_state == "latest", do: latest_query(time_range, "latest"), else: base_query
    pagination_attrs = fetch_pagination_attributes(base_query, page, media_state, sort_key, sort_direction)

    {:ok,
     assign(
       socket,
       Map.merge(pagination_attrs, %{
         base_query: base_query,
         action_feedback: nil,
         media_state: media_state,
         grouping: "latest",
         view_mode: if(session["view_mode"] == "grid", do: "grid", else: "list"),
         time_range: time_range,
         error_type_filter: error_type_filter,
         sort_key: sort_key,
         sort_direction: sort_direction
       })
     )}
  end

  def handle_event("view_change", %{"view" => view}, socket) when view in ~w(list grid) do
    {:noreply, assign(socket, :view_mode, view)}
  end

  def handle_event("view_change", _params, socket), do: {:noreply, socket}

  def handle_event(
        "grouping_change",
        %{"grouping" => grouping},
        %{assigns: %{media_state: "latest"} = assigns} = socket
      )
      when grouping in ~w(latest source) do
    base_query = latest_query(assigns.time_range, grouping)
    pagination = fetch_pagination_attributes(base_query, 1, "latest", assigns.sort_key, assigns.sort_direction)
    {:noreply, assign(socket, Map.merge(pagination, %{base_query: base_query, grouping: grouping}))}
  end

  def handle_event("grouping_change", _params, socket), do: {:noreply, socket}

  def handle_event("latest_sort", %{"sort_key" => key, "sort_direction" => direction}, %{assigns: assigns} = socket)
      when direction in ~w(asc desc) do
    case Map.fetch(@sort_fields, key) do
      {:ok, sort_key} ->
        sort_direction = if direction == "asc", do: :asc, else: :desc
        pagination = fetch_pagination_attributes(assigns.base_query, 1, assigns.media_state, sort_key, sort_direction)
        {:noreply, assign(socket, Map.merge(pagination, %{sort_key: sort_key, sort_direction: sort_direction}))}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("latest_sort", %{"sort" => choice}, socket) when is_binary(choice) do
    case String.split(choice, ":") do
      [key, direction] -> handle_event("latest_sort", %{"sort_key" => key, "sort_direction" => direction}, socket)
      _invalid -> {:noreply, socket}
    end
  end

  def handle_event("latest_sort", _params, socket), do: {:noreply, socket}

  def handle_event("page_change", %{"direction" => direction}, %{assigns: assigns} = socket) do
    direction = if direction == "inc", do: 1, else: -1
    new_page = assigns.page + direction

    new_assigns =
      fetch_pagination_attributes(
        assigns.base_query,
        new_page,
        assigns.media_state,
        assigns.sort_key,
        assigns.sort_direction
      )

    {:noreply, assign(socket, new_assigns)}
  end

  def handle_event("sort_update", %{"sort_key" => "exclusion_reason"}, %{assigns: %{media_state: state}} = socket)
      when state != "excluded",
      do: {:noreply, socket}

  def handle_event("sort_update", %{"sort_key" => sort_key}, %{assigns: assigns} = socket) do
    case Map.fetch(@sort_fields, sort_key) do
      {:ok, new_sort_key} ->
        new_sort_direction = get_sort_direction(assigns.sort_key, new_sort_key, assigns.sort_direction)

        new_assigns =
          fetch_pagination_attributes(
            assigns.base_query,
            1,
            assigns.media_state,
            new_sort_key,
            new_sort_direction
          )

        {:noreply,
         assign(socket, Map.merge(new_assigns, %{sort_key: new_sort_key, sort_direction: new_sort_direction}))}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("filter_error_type", %{"error_type" => error_type}, %{assigns: assigns} = socket) do
    error_type_filter = if Map.has_key?(@error_type_filters, error_type), do: error_type, else: "all"
    base_query = generate_base_query(assigns.media_state, error_type_filter)

    pagination_attrs =
      fetch_pagination_attributes(
        base_query,
        1,
        assigns.media_state,
        assigns.sort_key,
        assigns.sort_direction
      )

    {:noreply,
     assign(socket, Map.merge(pagination_attrs, %{base_query: base_query, error_type_filter: error_type_filter}))}
  end

  def handle_event("reload_page", _params, %{assigns: assigns} = socket) do
    base_query =
      if assigns.media_state == "latest",
        do: latest_query(assigns.time_range, assigns.grouping),
        else: assigns.base_query

    new_assigns =
      fetch_pagination_attributes(
        base_query,
        assigns.page,
        assigns.media_state,
        assigns.sort_key,
        assigns.sort_direction
      )

    {:noreply, assign(socket, Map.put(new_assigns, :base_query, base_query))}
  end

  def handle_event("force_download", %{"media-id" => media_id}, %{assigns: assigns} = socket) do
    media_item = Media.get_media_item!(media_id)
    result = MediaDownloadWorker.kickoff_with_task(media_item, %{force: true, reset_last_error: true})
    socket = assign(socket, :action_feedback, JobActionHelpers.feedback(result))

    new_assigns =
      fetch_pagination_attributes(
        assigns.base_query,
        assigns.page,
        assigns.media_state,
        assigns.sort_key,
        assigns.sort_direction
      )

    {:noreply, assign(socket, new_assigns)}
  end

  def handle_event("retry_download", %{"media-id" => media_id}, %{assigns: assigns} = socket) do
    media_item = Media.get_media_item!(media_id)
    result = MediaDownloadWorker.kickoff_with_task(media_item, %{reset_last_error: true})
    socket = assign(socket, :action_feedback, JobActionHelpers.feedback(result))

    new_assigns =
      fetch_pagination_attributes(
        assigns.base_query,
        assigns.page,
        assigns.media_state,
        assigns.sort_key,
        assigns.sort_direction
      )

    {:noreply, assign(socket, new_assigns)}
  end

  def handle_event("retry_all_failed", _params, %{assigns: assigns} = socket) do
    results = DownloadingHelpers.retry_failed_download_tasks()
    socket = assign(socket, :action_feedback, JobActionHelpers.feedback(results))

    new_assigns =
      fetch_pagination_attributes(
        assigns.base_query,
        assigns.page,
        assigns.media_state,
        assigns.sort_key,
        assigns.sort_direction
      )

    {:noreply, assign(socket, new_assigns)}
  end

  def handle_event("force_retry_permanent", _params, %{assigns: assigns} = socket) do
    results = DownloadingHelpers.force_retry_permanent_download_tasks()
    socket = assign(socket, :action_feedback, JobActionHelpers.feedback(results))

    new_assigns =
      fetch_pagination_attributes(
        assigns.base_query,
        assigns.page,
        assigns.media_state,
        assigns.sort_key,
        assigns.sort_direction
      )

    {:noreply, assign(socket, new_assigns)}
  end

  def handle_event("stop_download", %{"task-id" => task_id}, %{assigns: assigns} = socket) do
    task = Repo.get(Task, task_id)

    if task do
      {:ok, _task} = Tasks.delete_task(task)
    end

    new_assigns =
      fetch_pagination_attributes(
        assigns.base_query,
        assigns.page,
        assigns.media_state,
        assigns.sort_key,
        assigns.sort_direction
      )

    {:noreply, assign(socket, new_assigns)}
  end

  def handle_info(%{topic: "job:state", event: "change", payload: payload}, %{assigns: assigns} = socket)
      when is_map(payload) do
    if refresh_required?(payload) do
      new_assigns =
        fetch_pagination_attributes(
          assigns.base_query,
          assigns.page,
          assigns.media_state,
          assigns.sort_key,
          assigns.sort_direction
        )

      {:noreply, assign(socket, new_assigns)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(%{topic: "job:state", event: "change"}, %{assigns: assigns} = socket) do
    new_assigns =
      fetch_pagination_attributes(
        assigns.base_query,
        assigns.page,
        assigns.media_state,
        assigns.sort_key,
        assigns.sort_direction
      )

    {:noreply, assign(socket, new_assigns)}
  end

  def handle_info(%{topic: "job:progress", event: "update", payload: payload}, socket) when is_map(payload) do
    updated_tasks =
      update_task_progress(socket.assigns.tasks_by_media_item_id, socket.assigns.records, payload)

    {:noreply, assign(socket, :tasks_by_media_item_id, updated_tasks)}
  end

  def handle_info(%{topic: "job:progress", event: "update"}, socket) do
    {:noreply, socket}
  end

  defp fetch_pagination_attributes(base_query, page, media_state, sort_key, sort_direction) do
    total_record_count = Repo.aggregate(base_query, :count, :id)
    total_pages = max(ceil(total_record_count / @limit), 1)
    page = NumberUtils.clamp(page, 1, total_pages)
    sorted_query = order_records(base_query, media_state, sort_key, sort_direction)

    sorted_query =
      if media_state == "excluded",
        do: select_merge(sorted_query, ^%{exclusion_reason: MediaQuery.exclusion_reason()}),
        else: sorted_query

    permanent_failure_count = permanent_failure_count(media_state)
    transient_failure_count = transient_failure_count(media_state)

    if media_state == "pending" do
      records = fetch_records(sorted_query, page)

      tasks_by_media_item_id = fetch_download_tasks(records)

      %{
        page: page,
        total_pages: total_pages,
        records: records,
        total_record_count: total_record_count,
        tasks_by_media_item_id: tasks_by_media_item_id,
        permanent_failure_count: permanent_failure_count,
        transient_failure_count: transient_failure_count
      }
    else
      records = fetch_records(sorted_query, page)

      %{
        page: page,
        total_pages: total_pages,
        records: records,
        total_record_count: total_record_count,
        tasks_by_media_item_id: fetch_download_tasks(records),
        permanent_failure_count: permanent_failure_count,
        transient_failure_count: transient_failure_count
      }
    end
  end

  defp transient_failure_count("failed") do
    MediaQuery.new()
    |> where(^dynamic(^MediaQuery.download_failed() and not (^MediaQuery.permanent_failure())))
    |> Repo.aggregate(:count, :id)
  end

  defp transient_failure_count(_media_state), do: 0

  defp permanent_failure_count("failed") do
    MediaQuery.new()
    |> where(^dynamic(^MediaQuery.permanent_failure()))
    |> Repo.aggregate(:count, :id)
  end

  defp permanent_failure_count(_media_state), do: 0

  defp fetch_records(base_query, page) do
    offset = (page - 1) * @limit

    base_query
    |> limit(^@limit)
    |> offset(^offset)
    |> Repo.all()
    |> Repo.preload(:source)
  end

  defp generate_base_query(media_state, error_type_filter) do
    query = generate_base_query_for_state(media_state)

    if media_state == "failed" do
      where(query, ^error_type_condition(error_type_filter))
    else
      query
    end
  end

  defp generate_base_query_for_state("latest"), do: MediaQuery.new()

  defp generate_base_query_for_state("pending") do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic(^MediaQuery.pending()))
    |> select(
      [m],
      struct(m, [
        :id,
        :uuid,
        :title,
        :uploaded_at,
        :inserted_at,
        :media_downloaded_at,
        :source_id,
        :last_error,
        :prevent_download,
        :prevent_culling,
        :error_type,
        :download_prevented_reason,
        :media_size_bytes,
        :thumbnail_filepath
      ])
    )
  end

  defp generate_base_query_for_state("excluded") do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic(^MediaQuery.excluded()))
  end

  defp generate_base_query_for_state("failed") do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic(^MediaQuery.download_failed()))
    |> select(
      [m],
      struct(m, [
        :id,
        :uuid,
        :title,
        :uploaded_at,
        :inserted_at,
        :media_downloaded_at,
        :source_id,
        :last_error,
        :prevent_download,
        :prevent_culling,
        :error_type,
        :download_prevented_reason,
        :media_size_bytes,
        :thumbnail_filepath
      ])
    )
  end

  defp generate_base_query_for_state("downloaded") do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic(^MediaQuery.downloaded()))
    |> select(
      [m],
      struct(m, [
        :id,
        :uuid,
        :title,
        :uploaded_at,
        :inserted_at,
        :media_downloaded_at,
        :source_id,
        :last_error,
        :prevent_download,
        :prevent_culling,
        :error_type,
        :download_prevented_reason,
        :media_size_bytes,
        :thumbnail_filepath
      ])
    )
  end

  defp normalize_time_range(params) do
    range = if params["range"] in ~w(day week custom), do: params["range"], else: "day"
    timezone = Application.fetch_env!(:pinchflat, :timezone)
    today = timezone |> DateTime.now!() |> DateTime.to_date()
    from = date_param(params, "from", Date.add(today, -6))
    to = date_param(params, "to", today)

    error =
      if range == "custom" do
        with {:ok, first} <- Date.from_iso8601(from),
             {:ok, last} <- Date.from_iso8601(to),
             true <- Date.compare(first, last) != :gt do
          nil
        else
          _ -> "Enter valid dates with From on or before To."
        end
      end

    %{range: range, from: from, to: to, error: error, timezone: timezone}
  end

  defp date_param(params, key, default) do
    case params[key] do
      nil -> Date.to_iso8601(default)
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  defp latest_query(time_range, grouping) do
    # Items the source's rules skip have their own Excluded tab, so Latest only shows media that will download.
    query =
      MediaQuery.new()
      |> MediaQuery.require_assoc(:media_profile)
      |> where(^dynamic(not (^MediaQuery.excluded())))
      |> filter_indexed_time(time_range)

    if grouping == "source", do: group_sources(query), else: query
  end

  defp filter_indexed_time(query, %{error: error}) when not is_nil(error), do: where(query, false)

  defp filter_indexed_time(query, %{range: "custom", from: first, to: last, timezone: timezone}) do
    first = start_of_date(Date.from_iso8601!(first), timezone)
    last = start_of_date(Date.add(Date.from_iso8601!(last), 1), timezone)
    where(query, [m], m.inserted_at >= ^first and m.inserted_at < ^last)
  end

  defp filter_indexed_time(query, %{range: range}) do
    days = if range == "week", do: 7, else: 1
    cutoff = DateTime.add(DateTime.utc_now(), -days, :day)
    where(query, [m], m.inserted_at >= ^cutoff)
  end

  defp start_of_date(date, timezone) do
    # Some zones change clocks at midnight; use the first instant of the local date.
    datetime =
      case DateTime.new(date, ~T[00:00:00], timezone) do
        {:ok, datetime} -> datetime
        {:ambiguous, first, _second} -> first
        {:gap, _before, next} -> next
      end

    DateTime.shift_zone!(datetime, "Etc/UTC")
  end

  defp group_sources(query) do
    latest_by_source =
      from(m in query,
        group_by: m.source_id,
        select: %{source_id: m.source_id, indexed_at: max(m.inserted_at)}
      )

    from(m in query,
      join: source in subquery(latest_by_source),
      on: source.source_id == m.source_id,
      order_by: [desc: source.indexed_at, asc: m.source_id]
    )
  end

  defp error_type_condition("permanent"), do: MediaQuery.permanent_failure()
  defp error_type_condition("transient"), do: dynamic([mi], not (^MediaQuery.permanent_failure()))
  defp error_type_condition(_), do: dynamic([_mi], true)

  defp order_records(base_query, "pending", nil, _sort_direction), do: order_pending_media(base_query)
  defp order_records(base_query, _media_state, nil, _sort_direction), do: order_by(base_query, desc: :id)

  defp order_records(base_query, "excluded", :exclusion_reason, direction) do
    order_by(base_query, ^[{direction, MediaQuery.exclusion_reason()}, asc: :id])
  end

  defp order_records(base_query, _media_state, sort_key, sort_direction) do
    sort_field = Map.fetch!(@sort_fields, Atom.to_string(sort_key))

    sort_expression = dynamic([media_item], field(media_item, ^sort_field))

    nulls_last_expression =
      dynamic([media_item], fragment("CASE WHEN ? IS NULL THEN 1 ELSE 0 END", ^sort_expression))

    from(media_item in base_query,
      order_by: ^[{:asc, nulls_last_expression}, {sort_direction, sort_expression}, asc: :id]
    )
  end

  defp exclusion_sort_label(:exclusion_reason, :asc), do: "Exclusion reason A–Z"
  defp exclusion_sort_label(:exclusion_reason, :desc), do: "Exclusion reason Z–A"
  defp exclusion_sort_label(_key, _direction), do: "Sort by exclusion reason"

  attr :item, :map, required: true
  attr :labelled, :boolean, default: false, doc: "names the reason for cards, which have no column header"

  defp exclusion_reason(assigns) do
    ~H"""
    <div class="min-w-0 whitespace-normal break-words text-sm text-theme-on-surface">
      <span :if={@labelled} class="mr-1 text-theme-on-surface-muted">Exclusion Reason:</span>{@item.exclusion_reason}
      <p :if={@item.exclusion_reason == "Download cutoff" && @item.uploaded_at} class="text-theme-on-surface-muted">
        Publication date {DateTime.to_date(@item.uploaded_at)} falls before the download cutoff {Source.effective_download_cutoff_date(
          @item.source
        )}.
      </p>
      <p :if={@item.exclusion_reason == "Indexing cutoff" && @item.uploaded_at} class="text-theme-on-surface-muted">
        Publication date {DateTime.to_date(@item.uploaded_at)} falls before the Indexing Cutoff Date {@item.source.index_cutoff_date}.
      </p>
    </div>
    """
  end

  defp format_datetime(nil), do: ""

  defp format_datetime(datetime) do
    TextComponents.datetime_in_zone(%{datetime: datetime, format: "%Y-%m-%d %H:%M"})
  end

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
        (task.progress_status || "Queued")
        |> maybe_append_speed(speed_bytes)
    end
  end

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

  attr :media_item, :map, required: true
  attr :task, :any, default: nil

  defp media_status(assigns) do
    {label, class} = media_status_presentation(assigns.media_item, assigns.task)
    assigns = assign(assigns, label: label, class: class)

    ~H"""
    <span
      data-media-status={@media_item.id}
      class={["inline-flex whitespace-nowrap rounded-full px-2.5 py-1 text-xs font-medium", @class]}
    >
      {@label}
    </span>
    """
  end

  defp media_status_presentation(_item, %{job: %{state: "executing"}}),
    do: {"Downloading", "bg-theme-primary-container text-theme-on-primary-container"}

  defp media_status_presentation(_item, %{job: %{state: state}}) when state in ~w(available scheduled retryable),
    do:
      {if(state == "retryable", do: "Retrying", else: "Queued"),
       "bg-theme-primary-container text-theme-on-primary-container"}

  defp media_status_presentation(item, _task) do
    cond do
      item.media_filepath != nil -> {"Downloaded", "theme-badge-success"}
      item.prevent_download and item.download_prevented_reason != :error -> {"Prevented", "theme-badge-warning"}
      item.last_error != nil -> failure_presentation(item.error_type)
      true -> {"Pending", "bg-theme-surface-4 text-theme-on-surface-muted"}
    end
  end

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

  defp refresh_required?(payload) do
    payload[:media_item_id] ||
      indexing_worker?(payload[:worker]) ||
      media_download_worker?(payload[:worker])
  end

  defp media_download_worker?(worker), do: is_binary(worker) and String.ends_with?(worker, "MediaDownloadWorker")

  defp indexing_worker?(worker),
    do: worker in ["Pinchflat.FastIndexing.FastIndexingWorker", "Pinchflat.SlowIndexing.MediaCollectionIndexingWorker"]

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
end
