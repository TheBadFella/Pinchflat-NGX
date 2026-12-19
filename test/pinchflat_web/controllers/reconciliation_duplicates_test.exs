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

      item_a =
        media_item_fixture(%{source_id: source_a.id, media_id: shared_id, video_height: 1080, video_codec: "vp9"})

      item_b =
        media_item_fixture(%{source_id: source_b.id, media_id: shared_id, video_height: 720, video_codec: "avc1"})

      conn = get(conn, ~p"/reconciliation/duplicates")
      response = html_response(conn, 200)
      assert response =~ shared_id
      assert response =~ "Channel Source"
      assert response =~ "Playlist Source"
      assert response =~ "2 sources"
      assert response =~ ~s(href="/sources/#{source_a.id}")
      assert response =~ ~s(href="/sources/#{source_a.id}/media/#{item_a.id}")
      assert response =~ ~s(href="/sources/#{source_b.id}/media/#{item_b.id}")
      refute response =~ item_a.uuid

      item_conn = get(recycle(conn), ~p"/sources/#{source_a.id}/media/#{item_a.id}")
      assert html_response(item_conn, 200)
    end

    test "distinguishes active watches from released watches", %{conn: conn} do
      shared_id = "dQw4w9WgXcQ"
      source_a = source_fixture(%{custom_name: "Active Watch Source", collection_type: :channel})
      source_b = source_fixture(%{custom_name: "Released Watch Source", collection_type: :playlist})

      item_a = media_item_fixture(%{source_id: source_a.id, media_id: shared_id})
      item_b = media_item_fixture(%{source_id: source_b.id, media_id: shared_id})

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      %Pinchflat.MediaWatch.MediaWatch{}
      |> Pinchflat.MediaWatch.MediaWatch.changeset(%{
        media_item_id: item_a.id,
        media_item_uuid: item_a.uuid,
        source_uuid: source_a.uuid,
        media_id: shared_id,
        started_at: now,
        ends_at: DateTime.add(now, 86_400, :second)
      })
      |> Pinchflat.Repo.insert!()

      %Pinchflat.MediaWatch.MediaWatch{}
      |> Pinchflat.MediaWatch.MediaWatch.changeset(%{
        media_item_id: item_b.id,
        media_item_uuid: item_b.uuid,
        source_uuid: source_b.uuid,
        media_id: shared_id,
        started_at: now,
        ends_at: DateTime.add(now, 86_400, :second),
        released_at: now
      })
      |> Pinchflat.Repo.insert!()

      conn = get(conn, ~p"/reconciliation/duplicates")
      response = html_response(conn, 200)
      assert response =~ "Protected"
      assert response =~ "None"
    end

    test "ignores non-string after query parameter", %{conn: conn} do
      conn = get(conn, "/reconciliation/duplicates?after[a]=1")
      assert html_response(conn, 200) =~ "Duplicate library videos"
    end
  end
end
