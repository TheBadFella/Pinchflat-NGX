defmodule Pinchflat.Pages.DeletionHistoryLive do
  @moduledoc """
  The Deletions tab of the home page's Media History: deleted sources and
  deleted media files, newest first, with what caused each deletion.
  """

  use PinchflatWeb, :live_view
  import Ecto.Query, warn: false

  alias Pinchflat.DeletionHistory
  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source
  alias PinchflatWeb.CustomComponents.TextComponents

  @per_page 25

  def mount(_params, _session, socket) do
    {:ok, load_page(socket, 1)}
  end

  def handle_event("page_change", %{"direction" => direction}, socket) do
    page = if direction == "inc", do: socket.assigns.page + 1, else: socket.assigns.page - 1
    {:noreply, load_page(socket, page |> max(1) |> min(socket.assigns.total_pages))}
  end

  def handle_event("reload_page", _params, socket), do: {:noreply, load_page(socket, socket.assigns.page)}

  def render(%{events: []} = assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-3">
      <.icon_button icon_name="hero-arrow-path" class="h-11 w-11 sm:h-10 sm:w-10" phx-click="reload_page" tooltip="Refresh" />
      <p class="ml-2">No deletions recorded yet. Deleted sources and media files will be listed here.</p>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="mb-4 flex flex-wrap items-center gap-3">
      <.icon_button icon_name="hero-arrow-path" class="h-11 w-11 sm:h-10 sm:w-10" phx-click="reload_page" tooltip="Refresh" />
      <p class="text-sm text-theme-on-surface-muted">
        Deleted sources and media files, newest first. A deleted source's URL is kept so you can add it again.
      </p>
    </div>

    <.table rows={@events} compact>
      <:col :let={event} label="Deleted At" column_class="hidden sm:table-cell">
        {format_datetime(event.inserted_at)}
      </:col>

      <:col :let={event} label="What" class="max-w-sm">
        <span class="block break-words font-medium">{subject(event)}</span>
        <span class="block text-sm text-theme-on-surface-muted">{detail(event)}</span>
        <div class="mt-2 space-y-1 text-sm sm:hidden">
          <p>{format_datetime(event.inserted_at)}</p>
          <p>{reason_label(event.reason)}</p>
          <.source_reference
            event={event}
            existing?={event.source_id in @existing_source_ids}
            show_name={event.kind != :source}
          />
        </div>
      </:col>

      <:col :let={event} label="Cause" column_class="hidden sm:table-cell">
        {reason_label(event.reason)}
      </:col>

      <:col :let={event} label="Source" column_class="hidden sm:table-cell" class="max-w-sm">
        <.source_reference event={event} existing?={event.source_id in @existing_source_ids} />
      </:col>
    </.table>

    <section class="mt-6 flex justify-center">
      <.live_pagination_controls page_number={@page} total_pages={@total_pages} />
    </section>
    """
  end

  attr :event, :map, required: true
  attr :existing?, :boolean, required: true
  attr :show_name, :boolean, default: true

  defp source_reference(assigns) do
    ~H"""
    <.subtle_link :if={@existing?} href={~p"/sources/#{@event.source_id}"}>{@event.source_name}</.subtle_link>

    <span :if={!@existing?} class="block break-words">
      <span :if={@show_name}>{@event.source_name}</span>
      <span :if={@event.source_url} class="block break-all text-sm text-theme-on-surface-muted">
        {@event.source_url}
      </span>
    </span>
    """
  end

  defp load_page(socket, page) do
    {events, total_pages} = DeletionHistory.list_page(page, @per_page)
    source_ids = events |> Enum.map(& &1.source_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    existing_source_ids =
      if source_ids == [],
        do: [],
        else: Repo.all(from s in Source, where: s.id in ^source_ids, select: s.id)

    assign(socket, events: events, page: page, total_pages: total_pages, existing_source_ids: existing_source_ids)
  end

  defp subject(%{kind: :source} = event), do: event.source_name || "Source ##{event.source_id}"
  defp subject(event), do: event.media_title || event.media_id || "Media item ##{event.media_item_id}"

  defp detail(%{kind: :source} = event) do
    type = if event.collection_type, do: String.capitalize(event.collection_type), else: "Source"
    entries = "#{event.item_count || 0} indexed #{if event.item_count == 1, do: "entry", else: "entries"}"
    "#{type} source deleted. #{source_file_detail(event)} Removed #{entries} across all download statuses."
  end

  defp detail(_event), do: "Media files deleted; the media item is kept"

  defp source_file_detail(%{files_deleted: false}), do: "Files were kept on disk."
  defp source_file_detail(%{media_files_removed: nil}), do: "File deletion was selected."
  defp source_file_detail(%{media_files_removed: 1}), do: "1 downloaded media file deleted."

  defp source_file_detail(%{media_files_removed: count}), do: "#{count} downloaded media files deleted."

  defp reason_label(:user), do: "You deleted it"
  defp reason_label(:retention), do: "Retention period ended"
  defp reason_label(:download_cutoff), do: "Published before the download cutoff"
  defp reason_label(:keep_newest), do: "Outside the newest videos to keep"
  defp reason_label(:media_profile_deleted), do: "Its media profile was deleted"

  defp format_datetime(datetime) do
    TextComponents.datetime_in_zone(%{datetime: datetime, format: "%Y-%m-%d %H:%M"})
  end
end
