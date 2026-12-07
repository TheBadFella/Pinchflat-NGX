defmodule Pinchflat.Database.PlaylistFilterModeMigrationSqliteTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  @moduletag :sqlite_only

  alias Pinchflat.Sources.Source

  @source_fields_at_migration ~w(
    id media_profile_id custom_name collection_id collection_name collection_type
    excluded_playlist_ids playlist_filter_mode playlist_exclusions_synced
  )a

  defmodule FixtureRepo do
    use Ecto.Repo, otp_app: :pinchflat, adapter: Ecto.Adapters.SQLite3
  end

  test "migrates existing SQLite sources to exclude mode while keeping excluded_playlist_ids" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Pinchflat.Repo)
    directory = Path.join(System.tmp_dir!(), "playlist-filter-mode-sqlite-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    load_extensions = Application.get_env(:pinchflat, Pinchflat.Repo, [])[:load_extensions] || []

    start_supervised!({FixtureRepo, database: Path.join(directory, "fixture.db"), load_extensions: load_extensions})

    on_exit(fn ->
      File.rm_rf!(directory)
    end)

    migrations_dir = Application.app_dir(:pinchflat, "priv/repo/migrations")
    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, to: 20_261_205_130_000)

    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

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
        INSERT INTO sources (uuid, original_url, collection_type, custom_name, collection_name, collection_id, media_profile_id, excluded_playlist_ids, playlist_exclusions_synced, inserted_at, updated_at)
        VALUES (?, 'https://www.youtube.com/@example', 'channel', 'Show', 'Show', 'UC123', ?, ?, ?, ?, ?) RETURNING id
        """,
        [Ecto.UUID.generate(), profile_id, ~s(["PLa","PLb"]), 1, now, now]
      )

    assert [20_261_206_120_000] = Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, to: 20_261_206_120_000)
    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, all: true)

    source =
      from(s in Source, where: s.id == ^source_id, select: struct(s, ^@source_fields_at_migration))
      |> FixtureRepo.one!()

    assert source.playlist_filter_mode == :exclude
    assert source.excluded_playlist_ids == ["PLa", "PLb"]
    assert source.playlist_exclusions_synced == true
  end
end
