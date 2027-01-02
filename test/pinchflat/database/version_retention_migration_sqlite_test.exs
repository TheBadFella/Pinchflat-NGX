defmodule Pinchflat.Database.VersionRetentionMigrationSqliteTest do
  use ExUnit.Case, async: false
  @moduletag :sqlite_only

  defmodule FixtureRepo do
    use Ecto.Repo, otp_app: :pinchflat, adapter: Ecto.Adapters.SQLite3
  end

  @migration {20_270_102_130_000, Pinchflat.Repo.Migrations.AddVersionRetentionPolicy}

  setup do
    unless Code.ensure_loaded?(Pinchflat.Repo.Migrations.AddVersionRetentionPolicy) do
      Code.require_file("priv/repo/migrations/20270102130000_add_version_retention_policy.exs")
    end

    directory = Path.join(System.tmp_dir!(), "retention-migration-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    start_supervised!({FixtureRepo, database: Path.join(directory, "fixture.db")})
    on_exit(fn -> File.rm_rf!(directory) end)

    for statement <- [
          "CREATE TABLE media_profiles (id INTEGER PRIMARY KEY, name TEXT)",
          "CREATE TABLE sources (id INTEGER PRIMARY KEY, custom_name TEXT)",
          "CREATE TABLE media_watches (id INTEGER PRIMARY KEY, archive_state TEXT, original_manifest_path TEXT)",
          "CREATE TABLE media_watch_events (id INTEGER PRIMARY KEY, media_watch_id INTEGER, kind TEXT)",
          "INSERT INTO media_profiles VALUES (1, 'keep')",
          "INSERT INTO sources VALUES (1, 'keep')",
          "INSERT INTO media_watches VALUES (1, 'published', 'one'), (2, 'published', 'two'), (3, 'none', NULL)",
          "INSERT INTO media_watch_events VALUES (1, 2, 'original_promoted'), (2, 1, 'duration')"
        ] do
      FixtureRepo.query!(statement)
    end

    :ok
  end

  test "keeps existing rows and archives, marks chosen versions and constrains values" do
    assert [20_270_102_130_000] = Ecto.Migrator.run(FixtureRepo, [@migration], :up, step: 1)

    assert rows("SELECT name, version_retention FROM media_profiles") == [["keep", "preserve_original"]]
    assert rows("SELECT custom_name, version_retention FROM sources") == [["keep", nil]]

    assert rows("SELECT archive_state, original_manifest_path, archive_kind FROM media_watches ORDER BY id") == [
             ["published", "one", "original"],
             ["published", "two", "protected"],
             ["none", nil, "original"]
           ]

    for statement <- [
          "UPDATE media_profiles SET version_retention='other'",
          "UPDATE media_profiles SET version_retention=NULL",
          "UPDATE sources SET version_retention='other'",
          "UPDATE media_watches SET archive_kind='other'"
        ] do
      assert {:error, _} = FixtureRepo.query(statement)
    end

    assert [20_270_102_130_000] = Ecto.Migrator.run(FixtureRepo, [@migration], :down, step: 1)
    assert rows("SELECT * FROM media_profiles") == [[1, "keep"]]
    assert rows("SELECT * FROM sources") == [[1, "keep"]]
    assert length(rows("SELECT * FROM media_watches")) == 3
  end

  defp rows(statement), do: FixtureRepo.query!(statement).rows
end
