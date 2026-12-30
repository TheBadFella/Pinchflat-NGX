defmodule Pinchflat.Settings.ReconcilePlanLive do
  use PinchflatWeb, :live_view
  on_mount PinchflatWeb.Plugs.PostgresMigrationGate

  import Ecto.Query, warn: false

  alias Pinchflat.Repo
  alias Pinchflat.Reconciliation
  alias Pinchflat.Reconciliation.ReconcileWorker
  alias Pinchflat.Utils.NumberUtils

  @limit 20
  @filters ~w(all move adopt backfill delete redownload skip collision)
  # No Oban job:state broadcasts fire while a build or apply job runs, so poll
  # the DB-backed progress ourselves while a plan is in progress.
  @poll_interval_ms 2_000

  def render(%{plan: nil} = assigns) do
    ~H"""
    <div class="theme-surface-raised mb-6 px-5 py-5 sm:px-7.5">
      <h3 class="text-lg font-semibold text-theme-on-surface mb-2">Latest Run</h3>

      <p class="text-theme-on-surface-muted text-sm">
        No reconcile runs yet — scan and build a plan above to see what would change.
      </p>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="theme-surface-raised mb-6 px-5 py-5 sm:px-7.5">
      <div class="flex justify-between items-center mb-2 flex-wrap gap-3">
        <h3 class="text-lg font-semibold text-theme-on-surface">
          Latest Run — {scope_name(@plan)}
          <span class="text-theme-on-surface-muted text-sm">({humanize_mode(@plan.mode)})</span>
        </h3>

        <div class="flex items-center gap-3">
          <.icon_button icon_name="hero-arrow-path" phx-click="reload" tooltip="Refresh" />
          <.button
            :if={@plan.status == :ready && applyable_count(@plan) > 0}
            href={~p"/reconciliation/apply/#{@plan.id}"}
            method="post"
            data-confirm={apply_confirmation(@plan)}
            variant="primary"
          >
            <.icon name="hero-play" class="h-4 w-4 mr-1" /> Apply This Plan
          </.button>
        </div>
      </div>

      <div class="text-sm mb-4">
        <p id="reconcile-plan-status" role="status" class="break-words">
          <span class="text-theme-on-surface-muted">Status:</span>
          <span class={status_class(@plan)}>{status_line(@plan, @apply_run)}</span>
        </p>

        <p :if={@apply_run && @apply_run.started_at} class="text-theme-on-surface-muted mt-1">
          Elapsed time: {elapsed_time(@apply_run.started_at)}
        </p>
      </div>

      <div :if={@progress} class="mb-4">
        <p class="text-sm text-theme-on-surface font-medium mb-1">
          {@progress.processed} of {@progress.total} actions finished ({@progress.percent}%)
        </p>

        <div
          class="w-full bg-theme-surface-4 rounded-full h-2.5"
          role="progressbar"
          aria-label="Reconciliation actions finished"
          aria-valuenow={@progress.percent}
        >
          <div class="bg-theme-primary h-2.5 rounded-full transition-all" style={"width: #{@progress.percent}%"}></div>
        </div>
      </div>

      <div class="grid grid-cols-2 md:grid-cols-6 gap-4 mb-4">
        <div class="theme-surface-accent p-4">
          <p class="text-sm text-theme-on-surface-muted">Moves and relinks</p>

          <p class="text-2xl font-bold text-theme-on-surface">{@plan.move_count}</p>
        </div>

        <div class="theme-surface-accent p-4">
          <p class="text-sm text-theme-on-surface-muted">Backfills</p>

          <p class="text-2xl font-bold text-theme-on-surface">{@plan.backfill_count}</p>
        </div>

        <div class="theme-surface-accent p-4">
          <p class="text-sm text-theme-on-surface-muted">Deletions</p>

          <p class={"text-2xl font-bold #{if @plan.delete_count > 0, do: "theme-status-error", else: "text-theme-on-surface"}"}>
            {@plan.delete_count}
          </p>

          <p :if={@plan.delete_count > 0} class="text-xs theme-status-error mt-1">Files will be permanently deleted</p>
        </div>

        <div class="theme-surface-accent p-4">
          <p class="text-sm text-theme-on-surface-muted">Re-downloads</p>

          <p class={"text-2xl font-bold #{if @plan.redownload_count > 0, do: "theme-status-warning", else: "text-theme-on-surface"}"}>
            {@plan.redownload_count}
          </p>

          <p :if={@plan.redownload_count > 0} class="text-xs theme-status-warning mt-1">Uses bandwidth</p>
        </div>

        <div class="theme-surface-accent p-4">
          <p class="text-sm text-theme-on-surface-muted">Skipped</p>

          <p class="text-2xl font-bold text-theme-on-surface">{@plan.skip_count}</p>
        </div>

        <div class="theme-surface-accent p-4">
          <p class="text-sm text-theme-on-surface-muted">Collisions</p>

          <p class={"text-2xl font-bold #{if @plan.collision_count > 0, do: "theme-status-warning", else: "text-theme-on-surface"}"}>
            {@plan.collision_count}
          </p>
        </div>
      </div>

      <div class="flex gap-2 mb-4 flex-wrap">
        <button
          :for={filter <- filters()}
          phx-click="filter"
          phx-value-filter={filter}
          class={[
            "theme-touch-target inline-flex min-h-8 items-center rounded-full border px-3 py-1 text-sm font-medium transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-theme-primary/70 max-sm:min-h-11 max-sm:min-w-11",
            if(@filter == filter,
              do: "bg-theme-primary text-theme-on-primary border-theme-primary",
              else: "text-theme-on-surface-muted border-theme-outline hover:border-theme-primary"
            )
          ]}
        >
          {filter_label(filter)}
        </button>
      </div>

      <p :if={@records == []} class="text-theme-on-surface-muted text-sm">Nothing here for this filter.</p>

      <div :if={@records != []} class="max-w-full overflow-x-auto">
        <.table rows={@records} table_class="text-theme-on-surface text-sm">
          <:col :let={item} label="Action">
            <span class={action_class(item.action)}>{item.action}</span>
          </:col>

          <:col :let={item} label="File">{item.attribute}</:col>

          <:col :let={item} label="From" class="max-w-lg">
            <span class="break-all text-xs">{item.from_path}</span>
          </:col>

          <:col :let={item} label="To" class="max-w-lg">
            <span class="break-all text-xs">{item.to_path}</span>
          </:col>

          <:col :let={item} label="Status">{item.status}</:col>

          <:col :let={item} label="Detail" class="max-w-xs">
            <span class="text-xs text-theme-on-surface-muted">{item.detail}</span>
          </:col>
        </.table>
      </div>

      <section :if={@total_pages > 1} class="flex justify-center mt-5">
        <.live_pagination_controls page_number={@page} total_pages={@total_pages} />
      </section>
    </div>
    """
  end

  def mount(_params, _session, socket) do
    if connected?(socket), do: PinchflatWeb.Endpoint.subscribe("job:state")

    {:ok, load_assigns(socket, "all", 1)}
  end

  def handle_info(%{topic: "job:state", event: "change"}, %{assigns: assigns} = socket) do
    {:noreply, load_assigns(socket, assigns.filter, assigns.page)}
  end

  # Self-poll tick while a plan is building or applying — reload, then
  # reschedule only if it's still in progress (maybe_schedule_tick handles stop)
  def handle_info(:tick, %{assigns: assigns} = socket) do
    {:noreply, load_assigns(assign(socket, tick_scheduled: false), assigns.filter, assigns.page)}
  end

  def handle_event("reload", _params, %{assigns: assigns} = socket) do
    {:noreply, load_assigns(socket, assigns.filter, assigns.page)}
  end

  def handle_event("filter", %{"filter" => filter}, socket) when filter in @filters do
    {:noreply, load_assigns(socket, filter, 1)}
  end

  def handle_event("page_change", %{"direction" => direction}, %{assigns: assigns} = socket) do
    delta = if direction == "inc", do: 1, else: -1

    {:noreply, load_assigns(socket, assigns.filter, assigns.page + delta)}
  end

  defp load_assigns(socket, filter, page) do
    case Reconciliation.latest_plan() do
      nil ->
        assign(socket, plan: nil, filter: "all", page: 1, records: [], total_pages: 1, progress: nil)

      plan ->
        plan = Repo.preload(plan, :source)
        query = Reconciliation.plan_items_query(plan, filter_to_action(filter))
        total_record_count = Repo.aggregate(query, :count, :id)
        total_pages = max(ceil(total_record_count / @limit), 1)
        page = NumberUtils.clamp(page, 1, total_pages)
        records = query |> limit(^@limit) |> offset(^((page - 1) * @limit)) |> Repo.all()
        apply_run = if plan.status == :applying, do: ReconcileWorker.running_apply(plan.id)

        socket
        |> assign(
          plan: plan,
          filter: filter,
          page: page,
          records: records,
          total_pages: total_pages,
          apply_run: apply_run,
          progress: apply_progress(plan, apply_run)
        )
        |> maybe_schedule_tick()
    end
  end

  defp apply_progress(plan, %{stage: "processing"}) do
    case Reconciliation.apply_progress(plan) do
      %{total: 0} -> nil
      progress -> progress
    end
  end

  defp apply_progress(_plan, _apply_run), do: nil

  # Schedules one progress-poll tick while a plan is building or applying,
  # guarding against stacking timers (job:state reloads and ticks both flow through load_assigns)
  defp maybe_schedule_tick(socket) do
    in_progress? = socket.assigns.plan && socket.assigns.plan.status in [:building, :applying]

    if connected?(socket) && in_progress? && !socket.assigns[:tick_scheduled] do
      Process.send_after(self(), :tick, poll_interval_ms())
      assign(socket, tick_scheduled: true)
    else
      socket
    end
  end

  defp poll_interval_ms do
    Application.get_env(:pinchflat, :reconcile_poll_interval_ms) || @poll_interval_ms
  end

  defp filters, do: @filters

  defp filter_to_action("all"), do: nil
  defp filter_to_action("move"), do: :move
  defp filter_to_action("adopt"), do: :adopt
  defp filter_to_action("backfill"), do: :backfill
  defp filter_to_action("delete"), do: :delete
  defp filter_to_action("redownload"), do: :redownload
  defp filter_to_action("skip"), do: :skip
  defp filter_to_action("collision"), do: :collision

  defp filter_label("all"), do: "All"
  defp filter_label("move"), do: "Moves"
  defp filter_label("adopt"), do: "Use destination"
  defp filter_label("backfill"), do: "Backfills"
  defp filter_label("delete"), do: "Deletions"
  defp filter_label("redownload"), do: "Re-downloads"
  defp filter_label("skip"), do: "Skipped"
  defp filter_label("collision"), do: "Collisions"

  defp scope_name(%{source: %{custom_name: name}}) when is_binary(name), do: name
  defp scope_name(_plan), do: "All sources"

  defp humanize_mode(:local), do: "Local only"
  defp humanize_mode(:online), do: "Online mode"
  defp humanize_mode(:full), do: "Full sync"
  defp humanize_mode(other), do: to_string(other)

  defp applyable_count(plan) do
    plan.move_count + plan.backfill_count + plan.delete_count + plan.redownload_count
  end

  defp apply_confirmation(plan) do
    base =
      "Apply this plan? #{plan.move_count} move(s) or relink(s) and #{plan.backfill_count} backfill(s) will run. " <>
        "Job queues are paused while running jobs finish, then files are moved and the queues resume on their own."

    base
    |> maybe_append_delete_warning(plan)
    |> maybe_append_redownload_warning(plan)
  end

  defp maybe_append_delete_warning(text, %{delete_count: count}) when count > 0 do
    text <>
      " WARNING: #{count} sidecar file(s) whose setting is turned off will be PERMANENTLY DELETED. " <>
      "Review the Deletions filter before applying. This cannot be undone."
  end

  defp maybe_append_delete_warning(text, _plan), do: text

  defp maybe_append_redownload_warning(text, %{redownload_count: count}) when count > 0 do
    text <>
      " #{count} item(s) will be fully re-downloaded (this uses bandwidth). Review the Re-downloads filter first."
  end

  defp maybe_append_redownload_warning(text, _plan), do: text

  defp status_line(%{status: :applying}, %{stage: "waiting", blockers: workers}),
    do: "Waiting for running jobs to finish: #{workers}"

  defp status_line(%{status: :applying}, %{stage: "processing"}), do: "Processing files"
  defp status_line(%{status: :applying}, _apply_run), do: "Preparing to apply"
  defp status_line(plan, _apply_run), do: status_line(plan)

  defp status_line(%{status: :building}), do: "Scan in progress — this report fills in as it builds"

  defp status_line(%{status: :ready, error_message: message}) when is_binary(message) and message != "" do
    "Ready to review. #{message}"
  end

  defp status_line(%{status: :ready}), do: "Ready to review — nothing has been changed yet"

  defp status_line(%{status: :applied} = plan) do
    error_suffix = if plan.error_count > 0, do: " (#{plan.error_count} row(s) failed — see details below)", else: ""

    "Applied#{error_suffix}"
  end

  defp status_line(%{status: :failed} = plan), do: "Failed: #{plan.error_message}"
  defp status_line(%{status: :stale}), do: "Stale — superseded by a newer run or a settings change"

  defp elapsed_time(started_at) do
    seconds = max(DateTime.diff(DateTime.utc_now(), started_at), 0)
    "#{div(seconds, 60)}m #{rem(seconds, 60)}s"
  end

  defp status_class(%{status: :ready, error_message: message}) when is_binary(message) and message != "" do
    "theme-status-warning"
  end

  defp status_class(%{status: :ready}), do: "text-theme-primary"
  defp status_class(%{status: :applied}), do: "theme-status-success"
  defp status_class(%{status: :failed}), do: "theme-status-error"
  defp status_class(_plan), do: "text-theme-on-surface-muted"

  defp action_class(action) when action in [:move, :adopt], do: "text-theme-primary"
  defp action_class(:backfill), do: "theme-status-success"
  defp action_class(:delete), do: "theme-status-error"
  defp action_class(:redownload), do: "theme-status-warning"
  defp action_class(:collision), do: "theme-status-warning"
  defp action_class(_action), do: "text-theme-on-surface-muted"
end
