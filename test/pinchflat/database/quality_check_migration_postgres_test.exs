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
  alias Pinchflat.Profiles.MediaProfile
  alias Pinchflat.Repo

  @add_migration {20_261_205_130_000, Pinchflat.Repo.Migrations.AddQualityCheckFields}
  @minutes_migration {20_261_206_130_000, Pinchflat.Repo.Migrations.ChangeQualityCheckDelayToMinutes}

  setup_all do
    unless Code.ensure_loaded?(Pinchflat.Repo.Migrations.AddQualityCheckFields) do
      Code.require_file("priv/repo/migrations/20261205130000_add_quality_check_fields.exs")
    end

    unless Code.ensure_loaded?(Pinchflat.Repo.Migrations.ChangeQualityCheckDelayToMinutes) do
      Code.require_file("priv/repo/migrations/20261206130000_change_quality_check_delay_to_minutes.exs")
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

    assert [20_261_206_130_000, 20_261_205_130_000] =
             Ecto.Migrator.run(Repo, [@add_migration, @minutes_migration], :down, step: 2)

    try do
      %{rows: rows} =
        Repo.query!("""
        SELECT column_name FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'media_items'
        """)

      refute "quality_checked_at" in Enum.map(rows, &hd/1)
    after
      assert [20_261_205_130_000, 20_261_206_130_000] =
               Ecto.Migrator.run(Repo, [@add_migration, @minutes_migration], :up, all: true)
    end

    reloaded_downloaded = Repo.get!(MediaItem, downloaded.id)
    reloaded_not_downloaded = Repo.get!(MediaItem, not_downloaded.id)

    assert reloaded_downloaded.quality_checked_at == downloaded_at
    assert is_nil(reloaded_not_downloaded.quality_checked_at)

    on_exit(fn ->
      Repo.delete_all(from(m in MediaItem, where: m.source_id == ^source.id))
      Repo.delete_all(from(s in Pinchflat.Sources.Source, where: s.id == ^source.id))
      Repo.delete_all(from(p in MediaProfile, where: p.id == ^profile.id))
    end)
  end

  test "converts quality_check_delay_hours to quality_check_delay_minutes and back" do
    assert [20_261_206_130_000] = Ecto.Migrator.run(Repo, [@minutes_migration], :down, step: 1)

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    suffix = System.unique_integer([:positive])

    {hours_profile_id, nil_profile_id} =
      try do
        %{rows: [[hours_id]]} =
          Repo.query!(
            """
            INSERT INTO media_profiles (name, output_path_template, quality_check_delay_hours, inserted_at, updated_at)
            VALUES ($1, '{{ title }}.{{ ext }}', 2, $2, $2) RETURNING id
            """,
            ["Two Hours #{suffix}", now]
          )

        %{rows: [[nil_id]]} =
          Repo.query!(
            """
            INSERT INTO media_profiles (name, output_path_template, quality_check_delay_hours, inserted_at, updated_at)
            VALUES ($1, '{{ title }}.{{ ext }}', NULL, $2, $2) RETURNING id
            """,
            ["Disabled #{suffix}", now]
          )

        {hours_id, nil_id}
      after
        unless 20_261_206_130_000 in Ecto.Migrator.migrated_versions(Repo) do
          assert [20_261_206_130_000] = Ecto.Migrator.run(Repo, [@minutes_migration], :up, step: 1)
        end
      end

    hours_profile = Repo.get!(MediaProfile, hours_profile_id)
    nil_profile = Repo.get!(MediaProfile, nil_profile_id)

    assert hours_profile.quality_check_delay_minutes == 120
    assert is_nil(nil_profile.quality_check_delay_minutes)
    assert "quality_check_delay_minutes" in media_profile_columns()
    refute "quality_check_delay_hours" in media_profile_columns()

    Repo.query!("UPDATE media_profiles SET quality_check_delay_minutes = 90 WHERE id = $1", [hours_profile_id])
    assert [20_261_206_130_000] = Ecto.Migrator.run(Repo, [@minutes_migration], :down, step: 1)

    try do
      assert "quality_check_delay_hours" in media_profile_columns()
      refute "quality_check_delay_minutes" in media_profile_columns()

      assert [[2]] =
               Repo.query!("SELECT quality_check_delay_hours FROM media_profiles WHERE id = $1", [hours_profile_id]).rows

      assert [[nil]] =
               Repo.query!("SELECT quality_check_delay_hours FROM media_profiles WHERE id = $1", [nil_profile_id]).rows
    after
      assert [20_261_206_130_000] = Ecto.Migrator.run(Repo, [@minutes_migration], :up, step: 1)
    end

    on_exit(fn ->
      Repo.delete_all(from(p in MediaProfile, where: p.id in ^[hours_profile_id, nil_profile_id]))
    end)
  end

  defp media_profile_columns do
    Repo.query!("""
    SELECT column_name FROM information_schema.columns
    WHERE table_schema = current_schema() AND table_name = 'media_profiles'
    """).rows
    |> Enum.map(&hd/1)
  end
end
