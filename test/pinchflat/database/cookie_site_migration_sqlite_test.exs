defmodule Pinchflat.Database.CookieSiteMigrationSqliteTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  @moduletag :sqlite_only

  alias Pinchflat.Sources.Source

  @source_fields_at_migration ~w(
    id media_profile_id custom_name collection_id collection_name collection_type
    cookie_behaviour cookie_site
  )a

  defmodule FixtureRepo do
    use Ecto.Repo, otp_app: :pinchflat, adapter: Ecto.Adapters.SQLite3
  end

  test "migrates existing SQLite sources keeping cookie_site nil and existing cookie_behaviour" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Pinchflat.Repo)
    directory = Path.join(System.tmp_dir!(), "cookie-site-sqlite-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    load_extensions = Application.get_env(:pinchflat, Pinchflat.Repo, [])[:load_extensions] || []

    start_supervised!({FixtureRepo, database: Path.join(directory, "fixture.db"), load_extensions: load_extensions})

    on_exit(fn ->
      File.rm_rf!(directory)
    end)

    migrations_dir = Application.app_dir(:pinchflat, "priv/repo/migrations")
    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, to: 20_261_206_130_000)

    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    %{rows: [[profile_id]]} =
      FixtureRepo.query!(
        """
        INSERT INTO media_profiles (name, output_path_template, inserted_at, updated_at)
        VALUES ('Profile', '{{ title }}.{{ ext }}', ?, ?) RETURNING id
        """,
        [now, now]
      )

    %{rows: [[youtube_id]]} =
      FixtureRepo.query!(
        """
        INSERT INTO sources (uuid, original_url, collection_type, custom_name, collection_name, collection_id, media_profile_id, cookie_behaviour, inserted_at, updated_at)
        VALUES (?, 'https://www.youtube.com/@example', 'channel', 'YT', 'YT', 'UC123', ?, 'when_needed', ?, ?) RETURNING id
        """,
        [Ecto.UUID.generate(), profile_id, now, now]
      )

    %{rows: [[other_site_id]]} =
      FixtureRepo.query!(
        """
        INSERT INTO sources (uuid, original_url, collection_type, custom_name, collection_name, collection_id, media_profile_id, cookie_behaviour, inserted_at, updated_at)
        VALUES (?, 'https://vimeo.com/123', 'video', 'Vimeo', 'Vimeo', 'yt-dlp:abc', ?, 'all_operations', ?, ?) RETURNING id
        """,
        [Ecto.UUID.generate(), profile_id, now, now]
      )

    assert [20_261_206_140_000] = Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, to: 20_261_206_140_000)
    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, all: true)

    yt =
      from(s in Source, where: s.id == ^youtube_id, select: struct(s, ^@source_fields_at_migration))
      |> FixtureRepo.one!()

    other =
      from(s in Source, where: s.id == ^other_site_id, select: struct(s, ^@source_fields_at_migration))
      |> FixtureRepo.one!()

    assert is_nil(yt.cookie_site)
    assert yt.cookie_behaviour == :when_needed

    assert is_nil(other.cookie_site)
    assert other.cookie_behaviour == :all_operations
  end
end
