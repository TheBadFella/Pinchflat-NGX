defmodule PinchflatWeb.Sources.SourceStatisticsLive do
  @moduledoc false

  use PinchflatWeb, :live_view

  alias Pinchflat.Media
  alias Pinchflat.Sources.Source
  alias PinchflatWeb.Endpoint
  alias PinchflatWeb.Sources.MediaItemTableLive
  alias PinchflatWeb.Sources.SourceHTML

  @refresh_interval_ms 500

  @impl true
  def mount(_params, %{"source_id" => source_id, "statistics" => statistics}, socket) do
    socket = assign(socket, source_id: source_id, statistics: statistics, refresh_pending: false)

    if connected?(socket) do
      Endpoint.subscribe(MediaItemTableLive.reload_topic(source_id))
      Endpoint.subscribe("job:state")
      {:ok, refresh_statistics(socket)}
    else
      {:ok, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <SourceHTML.source_statistics statistics={@statistics} />
    """
  end

  @impl true
  def handle_info(%{topic: "media_table:" <> _source_id, event: "reload"}, socket) do
    {:noreply, refresh_statistics(socket)}
  end

  def handle_info(
        %{topic: "job:state", event: "change", payload: %{event: event, source_id: source_id}},
        %{assigns: %{source_id: source_id, refresh_pending: false}} = socket
      )
      when event in [:stop, :exception] do
    Process.send_after(self(), :refresh_statistics, @refresh_interval_ms)
    {:noreply, assign(socket, :refresh_pending, true)}
  end

  def handle_info(%{topic: "job:state", event: "change"}, socket), do: {:noreply, socket}

  def handle_info(:refresh_statistics, socket) do
    {:noreply, socket |> assign(:refresh_pending, false) |> refresh_statistics()}
  end

  defp refresh_statistics(socket) do
    assign(socket, :statistics, Media.source_media_statistics(%Source{id: socket.assigns.source_id}))
  end
end
