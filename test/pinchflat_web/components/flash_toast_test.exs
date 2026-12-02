defmodule PinchflatWeb.FlashToastTest do
  use PinchflatWeb.ConnCase

  import Pinchflat.SourcesFixtures

  test "shows a save confirmation as a toast instead of a banner", %{conn: conn} do
    source = source_fixture()

    conn = put(conn, ~p"/sources/#{source}", %{source: %{custom_name: "Renamed"}})
    html = conn |> recycle() |> get(redirected_to(conn)) |> html_response(200)

    toast = html |> LazyHTML.from_document() |> LazyHTML.query("#flash-group.theme-toast-stack #flash-info")
    assert LazyHTML.text(toast) =~ "Source updated successfully."
    refute html =~ "Success!"
  end

  test "keeps the connection notices hidden until the socket drops", %{conn: conn} do
    html = conn |> get(~p"/sources") |> html_response(200)
    document = LazyHTML.from_document(html)

    for id <- ~w(client-error server-error) do
      notice = LazyHTML.query(document, "#flash-group ##{id}")
      assert LazyHTML.attribute(notice, "hidden") == [""]
    end
  end
end
