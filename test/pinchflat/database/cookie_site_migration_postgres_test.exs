defmodule Pinchflat.Database.CookieSiteMigrationPostgresTest do
  @moduledoc """
  Run in an isolated PostgreSQL database with --include migration_schema:
      docker compose -f docker/docker-compose.postgres.migrations.yml run --rm phx mix test --include migration_schema test/pinchflat/database/cookie_site_migration_postgres_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :postgres_only
  @moduletag :migration_schema

  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures
  import Ecto.Query

  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source

  @migration {20_261_206_140_000, Pinchflat.Repo.Migrations.AddCookieSiteToSources}

  setup_all do
    unless Code.ensure_loaded?(Pinchflat.Repo.Migrations.AddCookieSiteToSources) do
      Code.require_file("priv/repo/migrations/20261206140000_add_cookie_site_to_sources.exs")
    end

    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual) end)
    :ok
  end

  test "migrates existing PostgreSQL sources keeping cookie_site nil and existing cookie_behaviour" do
    profile = media_profile_fixture()
    youtube_source = source_fixture(%{media_profile_id: profile.id, cookie_behaviour: :when_needed})

    other_source =
      source_fixture(%{
        media_profile_id: profile.id,
        collection_type: :video,
        collection_id: "yt-dlp:pg-migration-test",
        original_url: "https://vimeo.com/123",
        cookie_behaviour: :all_operations
      })

    assert [20_261_206_140_000] = Ecto.Migrator.run(Repo, [@migration], :down, step: 1)

    try do
      %{rows: rows} =
        Repo.query!("""
        SELECT column_name FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'sources'
        """)

      refute "cookie_site" in Enum.map(rows, &hd/1)
    after
      assert [20_261_206_140_000] = Ecto.Migrator.run(Repo, [@migration], :up, step: 1)
    end

    reloaded_yt = Repo.get!(Source, youtube_source.id)
    assert is_nil(reloaded_yt.cookie_site)
    assert reloaded_yt.cookie_behaviour == :when_needed

    reloaded_other = Repo.get!(Source, other_source.id)
    assert is_nil(reloaded_other.cookie_site)
    assert reloaded_other.cookie_behaviour == :all_operations

    on_exit(fn ->
      Repo.delete_all(from(s in Source, where: s.id in ^[youtube_source.id, other_source.id]))
      Repo.delete_all(from(p in Pinchflat.Profiles.MediaProfile, where: p.id == ^profile.id))
    end)
  end
end
