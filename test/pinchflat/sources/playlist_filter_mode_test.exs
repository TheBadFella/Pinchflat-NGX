defmodule Pinchflat.Sources.PlaylistFilterModeTest do
  use Pinchflat.DataCase

  import Mox
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Sources.PlaylistMemberships
  alias Pinchflat.Sources.Source

  setup :verify_on_exit!

  defp base_attrs do
    %{
      original_url: "https://www.youtube.com/@example",
      media_profile_id: 1,
      collection_type: :channel,
      collection_id: "UC" <> String.duplicate("x", 22)
    }
  end

  describe "playlist_filter_mode changeset validation and normalization" do
    test "defaults to :exclude" do
      cs = Source.changeset(%Source{}, base_attrs())
      assert cs.valid?
      assert get_field(cs, :playlist_filter_mode) == :exclude
    end

    test "normalizes :include with an empty playlist list to :exclude with []" do
      for extra <- [%{}, %{excluded_playlist_ids: []}, %{excluded_playlist_ids: [""]}] do
        cs = Source.changeset(%Source{}, Map.merge(base_attrs(), Map.put(extra, :playlist_filter_mode, :include)))
        assert cs.valid?
        assert get_field(cs, :playlist_filter_mode) == :exclude
        assert get_field(cs, :excluded_playlist_ids) == []
        assert get_field(cs, :playlist_exclusions_synced)
      end

      source =
        source_fixture(%{excluded_playlist_ids: ["PLone"], playlist_filter_mode: :include})

      cs = Source.changeset(source, %{playlist_filter_mode: :include, excluded_playlist_ids: [""]})
      assert cs.valid?
      assert get_field(cs, :playlist_filter_mode) == :exclude
      assert get_field(cs, :excluded_playlist_ids) == []
      assert get_field(cs, :playlist_exclusions_synced)
    end

    test "accepts :include when at least one playlist is selected" do
      cs =
        Source.changeset(
          %Source{},
          Map.merge(base_attrs(), %{playlist_filter_mode: :include, excluded_playlist_ids: ["PLone"]})
        )

      assert cs.valid?
      assert get_field(cs, :playlist_filter_mode) == :include
      assert get_field(cs, :excluded_playlist_ids) == ["PLone"]
      refute get_field(cs, :playlist_exclusions_synced)
    end

    test "forces playlist and video sources to :exclude with an empty list" do
      for type <- [:playlist, :video] do
        cs =
          Source.changeset(%Source{}, %{
            original_url: "https://www.youtube.com/playlist?list=PLone",
            media_profile_id: 1,
            collection_type: type,
            collection_id: "PLone",
            playlist_filter_mode: :include,
            excluded_playlist_ids: ["PLone", "PLtwo"]
          })

        assert cs.valid?
        assert get_field(cs, :playlist_filter_mode) == :exclude
        assert get_field(cs, :excluded_playlist_ids) == []
        assert get_field(cs, :playlist_exclusions_synced)
      end

      for type <- [:playlist, :video] do
        cs =
          Source.changeset(
            %Source{},
            %{
              original_url: "https://www.youtube.com/playlist?list=PLone",
              media_profile_id: 1,
              source_type: type,
              playlist_filter_mode: :include,
              excluded_playlist_ids: ["PLone"]
            },
            :initial
          )

        assert cs.valid?
        assert get_field(cs, :playlist_filter_mode) == :exclude
        assert get_field(cs, :excluded_playlist_ids) == []
      end
    end

    test "changing mode on a source with selected playlists resets playlist_exclusions_synced" do
      source =
        source_fixture(%{excluded_playlist_ids: ["PLone"], playlist_filter_mode: :exclude})
        |> Ecto.Changeset.change(playlist_exclusions_synced: true)
        |> Repo.update!()

      assert source.playlist_exclusions_synced

      cs = Source.changeset(source, %{playlist_filter_mode: :include})
      assert cs.valid?
      refute get_field(cs, :playlist_exclusions_synced)
      assert Map.get(cs.changes, :playlist_exclusions_synced) == false
    end
  end

  describe "PlaylistMemberships.refresh/1 mode guard" do
    test "does not mark synced when playlist_filter_mode changes during refresh" do
      channel_id = "UC" <> String.duplicate("b", 22)

      source =
        source_fixture(%{
          collection_type: :channel,
          collection_id: channel_id,
          excluded_playlist_ids: ["PLkeep"],
          playlist_filter_mode: :include
        })

      expect(YtDlpRunnerMock, :run, fn
        "https://www.youtube.com/playlist?list=PLkeep", :get_playlist_memberships, _, "%(.{id})j", _ ->
          Repo.update_all(
            from(s in Source, where: s.id == ^source.id),
            set: [playlist_filter_mode: "exclude"]
          )

          {:ok, Jason.encode!(%{"id" => "vid1"})}
      end)

      assert {:error, :source_changed} = PlaylistMemberships.refresh(source)
      refute Repo.reload!(source).playlist_exclusions_synced
    end
  end
end
