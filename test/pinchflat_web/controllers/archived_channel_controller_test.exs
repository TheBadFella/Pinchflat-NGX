defmodule PinchflatWeb.Sources.ArchivedChannelControllerTest do
  use PinchflatWeb.ConnCase

  import Pinchflat.ProfilesFixtures

  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source

  test "an offline channel form creates an archive and opens local import", %{conn: conn} do
    profile = media_profile_fixture()
    channel = "UC" <> String.duplicate("a", 22)

    assert conn |> get(~p"/sources/new") |> html_response(200) =~ "/sources/archived/new"
    assert conn |> recycle() |> get(~p"/sources/archived/new") |> html_response(200) =~ "Add Archived Channel"

    result =
      conn
      |> recycle()
      |> post(~p"/sources/archived",
        source: %{custom_name: "Deleted channel archive", collection_id: channel, media_profile_id: profile.id}
      )

    archived = Repo.get_by!(Source, collection_id: channel)
    assert archived.archived_at
    assert redirected_to(result) == ~p"/sources/#{archived}/import_downloads"
    assert Repo.aggregate(Oban.Job, :count) == 0
  end

  test "shows a validation error for a handle", %{conn: conn} do
    profile = media_profile_fixture()

    result =
      post(conn, ~p"/sources/archived",
        source: %{custom_name: "Archive", collection_id: "@oldchannel", media_profile_id: profile.id}
      )

    assert html_response(result, 422) =~ "must be a YouTube channel ID starting with UC"
  end
end
