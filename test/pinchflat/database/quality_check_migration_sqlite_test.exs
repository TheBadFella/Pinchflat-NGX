defmodule Pinchflat.Database.QualityCheckMigrationSqliteTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  @moduletag :sqlite_only

  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Profiles.MediaProfile

  defmodule FixtureRepo do
    use Ecto.Repo, otp_app: :pinchflat, adapter: Ecto.Adapters.SQLite3
  end

  test "backfills quality_checked_at from media_downloaded_at only for downloaded items" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Pinchflat.Repo)
    directory = Path.join(System.tmp_dir!(), "quality-check-sqlite-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    load_extensions = Application.get_env(:pinchflat, Pinchflat.Repo, [])[:load_extensions] || []

    start_supervised!(
      {FixtureRepo, database: Path.join(directory, "fixture.db"), load_extensions: load_extensions, pool_size: 1}
    )

    on_exit(fn ->
      File.rm_rf!(directory)
    end)

    migrations_dir = Application.app_dir(:pinchflat, "priv/repo/migrations")
    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, to: 20_261_205_120_000)

    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
    downloaded_at = ~N[2026-12-01 12:00:00]

    %{rows: [[profile_id]]} =
      FixtureRepo.query!(
        """
        INSERT INTO media_profiles (name, output_path_template, inserted_at, updated_at)
        VALUES ('Profile', '{{ title }}.{{ ext }}', ?, ?) RETURNING id
        """,
        [now, now]
      )

    %{rows: [[source_id]]} =
      FixtureRepo.query!(
        """
        INSERT INTO sources (uuid, original_url, collection_type, custom_name, collection_name, collection_id, media_profile_id, inserted_at, updated_at)
        VALUES (?, 'https://www.youtube.com/@example', 'channel', 'Show', 'Show', 'UC123', ?, ?, ?) RETURNING id
        """,
        [Ecto.UUID.generate(), profile_id, now, now]
      )

    %{rows: [[downloaded_id]]} =
      FixtureRepo.query!(
        """
        INSERT INTO media_items (uuid, title, original_url, media_id, source_id, uploaded_at, media_downloaded_at, media_filepath, inserted_at, updated_at)
        VALUES (?, 'Downloaded', 'https://www.youtube.com/watch?v=1', 'vid1', ?, ?, ?, '/tmp/vid1.mp4', ?, ?) RETURNING id
        """,
        [Ecto.UUID.generate(), source_id, downloaded_at, downloaded_at, now, now]
      )

    %{rows: [[pending_id]]} =
      FixtureRepo.query!(
        """
        INSERT INTO media_items (uuid, title, original_url, media_id, source_id, uploaded_at, media_downloaded_at, media_filepath, inserted_at, updated_at)
        VALUES (?, 'Pending', 'https://www.youtube.com/watch?v=2', 'vid2', ?, ?, NULL, NULL, ?, ?) RETURNING id
        """,
        [Ecto.UUID.generate(), source_id, downloaded_at, now, now]
      )

    assert [20_261_205_130_000] = Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, to: 20_261_205_130_000)
    # Migrate to latest before preloading or querying with current schemas.
    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, all: true)

    downloaded = FixtureRepo.one!(from(mi in MediaItem, where: mi.id == ^downloaded_id))
    pending = FixtureRepo.one!(from(mi in MediaItem, where: mi.id == ^pending_id))

    assert downloaded.quality_checked_at == downloaded.media_downloaded_at
    assert is_nil(pending.quality_checked_at)
  end

  test "converts quality_check_delay_hours to quality_check_delay_minutes and back" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Pinchflat.Repo)
    directory = Path.join(System.tmp_dir!(), "quality-check-minutes-sqlite-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    load_extensions = Application.get_env(:pinchflat, Pinchflat.Repo, [])[:load_extensions] || []

    start_supervised!(
      {FixtureRepo, database: Path.join(directory, "fixture.db"), load_extensions: load_extensions, pool_size: 1}
    )

    on_exit(fn ->
      File.rm_rf!(directory)
    end)

    migrations_dir = Application.app_dir(:pinchflat, "priv/repo/migrations")
    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, to: 20_261_205_130_000)

    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    %{rows: [[hours_profile_id]]} =
      FixtureRepo.query!(
        """
        INSERT INTO media_profiles (name, output_path_template, quality_check_delay_hours, inserted_at, updated_at)
        VALUES ('Two Hours', '{{ title }}.{{ ext }}', 2, ?, ?) RETURNING id
        """,
        [now, now]
      )

    %{rows: [[nil_profile_id]]} =
      FixtureRepo.query!(
        """
        INSERT INTO media_profiles (name, output_path_template, quality_check_delay_hours, inserted_at, updated_at)
        VALUES ('Disabled', '{{ title }}.{{ ext }}', NULL, ?, ?) RETURNING id
        """,
        [now, now]
      )

    assert 20_261_206_130_000 in Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, to: 20_261_206_130_000)
    # Migrate to latest before preloading or querying with current schemas.
    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, all: true)

    columns_after_up =
      FixtureRepo.query!("PRAGMA table_info(media_profiles)").rows
      |> Enum.map(&Enum.at(&1, 1))

    assert "quality_check_delay_minutes" in columns_after_up
    refute "quality_check_delay_hours" in columns_after_up

    hours_profile = FixtureRepo.one!(from(mp in MediaProfile, where: mp.id == ^hours_profile_id))
    nil_profile = FixtureRepo.one!(from(mp in MediaProfile, where: mp.id == ^nil_profile_id))

    assert hours_profile.quality_check_delay_minutes == 120
    assert is_nil(nil_profile.quality_check_delay_minutes)

    FixtureRepo.query!("UPDATE media_profiles SET quality_check_delay_minutes = 90 WHERE id = ?", [hours_profile_id])

    assert 20_261_206_130_000 in Ecto.Migrator.run(FixtureRepo, migrations_dir, :down, to: 20_261_206_120_000)

    columns_after_down =
      FixtureRepo.query!("PRAGMA table_info(media_profiles)").rows
      |> Enum.map(&Enum.at(&1, 1))

    assert "quality_check_delay_hours" in columns_after_down
    refute "quality_check_delay_minutes" in columns_after_down

    assert [[2]] =
             FixtureRepo.query!("SELECT quality_check_delay_hours FROM media_profiles WHERE id = ?", [hours_profile_id]).rows

    assert [[nil]] =
             FixtureRepo.query!("SELECT quality_check_delay_hours FROM media_profiles WHERE id = ?", [nil_profile_id]).rows

    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, all: true)
  end
end
