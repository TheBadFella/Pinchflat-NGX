defmodule PinchflatWeb.Settings.ReconciliationDuplicatesTest do
  use PinchflatWeb.ConnCase, async: true

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  describe "GET /reconciliation/duplicates" do
    test "renders empty state when no duplicate YouTube video IDs exist", %{conn: conn} do
      conn = get(conn, ~p"/reconciliation/duplicates")
      response = html_response(conn, 200)
      assert response =~ "Duplicate library videos"
      assert response =~ "No duplicate YouTube video IDs found across sources."
    end

    test "renders duplicate YouTube video IDs across sources", %{conn: conn} do
      shared_id = "dQw4w9WgXcQ"
      source_a = source_fixture(%{custom_name: "Channel Source", collection_type: :channel})
      source_b = source_fixture(%{custom_name: "Playlist Source", collection_type: :playlist})

      media_item_fixture(%{source_id: source_a.id, media_id: shared_id, video_height: 1080, video_codec: "vp9"})
      media_item_fixture(%{source_id: source_b.id, media_id: shared_id, video_height: 720, video_codec: "avc1"})

      conn = get(conn, ~p"/reconciliation/duplicates")
      response = html_response(conn, 200)
      assert response =~ shared_id
      assert response =~ "Channel Source"
      assert response =~ "Playlist Source"
      assert response =~ "2 sources"
    end
  end
end
