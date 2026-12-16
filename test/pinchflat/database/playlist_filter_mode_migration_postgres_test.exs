defmodule Pinchflat.Database.PlaylistFilterModeMigrationPostgresTest do
  @moduledoc """
  Run in an isolated PostgreSQL database with --include migration_schema:
      docker compose -f docker/docker-compose.postgres.migrations.yml run --rm phx mix test --include migration_schema test/pinchflat/database/playlist_filter_mode_migration_postgres_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :postgres_only
  @moduletag :migration_schema

  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures
  import Ecto.Query

  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source

  @migration {20_261_206_120_000, Pinchflat.Repo.Migrations.AddPlaylistFilterModeToSources}

  setup_all do
    unless Code.ensure_loaded?(Pinchflat.Repo.Migrations.AddPlaylistFilterModeToSources) do
      Code.require_file("priv/repo/migrations/20261206120000_add_playlist_filter_mode_to_sources.exs")
    end

    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual) end)
    :ok
  end

  test "migrates existing PostgreSQL sources to exclude mode while keeping excluded_playlist_ids" do
    profile = media_profile_fixture()
    source = source_fixture(%{media_profile_id: profile.id, excluded_playlist_ids: ["PLa", "PLb"]})

    assert [20_261_206_120_000] = Ecto.Migrator.run(Repo, [@migration], :down, step: 1)

    try do
      %{rows: rows} =
        Repo.query!("""
        SELECT column_name FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'sources'
        """)

      refute "playlist_filter_mode" in Enum.map(rows, &hd/1)
    after
      assert [20_261_206_120_000] = Ecto.Migrator.run(Repo, [@migration], :up, step: 1)
    end

    reloaded = Repo.get!(Source, source.id)
    assert reloaded.playlist_filter_mode == :exclude
    assert reloaded.excluded_playlist_ids == ["PLa", "PLb"]

    on_exit(fn ->
      Repo.delete_all(from(s in Source, where: s.id == ^source.id))
      Repo.delete_all(from(p in Pinchflat.Profiles.MediaProfile, where: p.id == ^profile.id))
    end)
  end
end
