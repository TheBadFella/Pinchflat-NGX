defmodule PinchflatWeb.OtherSitesController do
  @moduledoc "Renders the experimental downloader for other websites."
  use PinchflatWeb, :controller

  def index(conn, _params), do: render(conn, :index, page_title: "Other Websites")
end
