defmodule Pinchflat.Database.QualityCheckMigrationPostgresTest do
  @moduledoc """
  Run in an isolated PostgreSQL database with --include migration_schema:
      docker compose -f docker/docker-compose.postgres.migrations.yml run --rm phx mix test --include migration_schema test/pinchflat/database/quality_check_migration_postgres_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :postgres_only
  @moduletag :migration_schema

  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures
  import Ecto.Query

  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Repo

  @migration {20_261_205_130_000, Pinchflat.Repo.Migrations.AddQualityCheckFields}

  setup_all do
    unless Code.ensure_loaded?(Pinchflat.Repo.Migrations.AddQualityCheckFields) do
      Code.require_file("priv/repo/migrations/20261205130000_add_quality_check_fields.exs")
    end

    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual) end)
    :ok
  end

  test "backfills quality_checked_at from media_downloaded_at only for downloaded items" do
    profile = media_profile_fixture()
    source = source_fixture(%{media_profile_id: profile.id})
    downloaded_at = ~U[2026-12-01 12:00:00Z]

    downloaded =
      media_item_fixture(%{
        source_id: source.id,
        media_downloaded_at: downloaded_at,
        quality_checked_at: nil
      })

    not_downloaded =
      media_item_fixture(%{
        source_id: source.id,
        media_filepath: nil,
        media_downloaded_at: nil,
        quality_checked_at: nil
      })

    assert [20_261_205_130_000] = Ecto.Migrator.run(Repo, [@migration], :down, step: 1)

    try do
      %{rows: rows} =
        Repo.query!("""
        SELECT column_name FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'media_items'
        """)

      refute "quality_checked_at" in Enum.map(rows, &hd/1)
    after
      assert [20_261_205_130_000] = Ecto.Migrator.run(Repo, [@migration], :up, step: 1)
    end

    reloaded_downloaded = Repo.get!(MediaItem, downloaded.id)
    reloaded_not_downloaded = Repo.get!(MediaItem, not_downloaded.id)

    assert reloaded_downloaded.quality_checked_at == downloaded_at
    assert is_nil(reloaded_not_downloaded.quality_checked_at)

    on_exit(fn ->
      Repo.delete_all(from(m in MediaItem, where: m.source_id == ^source.id))
      Repo.delete_all(from(s in Pinchflat.Sources.Source, where: s.id == ^source.id))
      Repo.delete_all(from(p in Pinchflat.Profiles.MediaProfile, where: p.id == ^profile.id))
    end)
  end
end
