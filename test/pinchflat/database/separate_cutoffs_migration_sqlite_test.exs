defmodule Pinchflat.Database.SeparateCutoffsMigrationSqliteTest do
  use ExUnit.Case, async: false
  @moduletag :sqlite_only

  defmodule FixtureRepo do
    use Ecto.Repo, otp_app: :pinchflat, adapter: Ecto.Adapters.SQLite3
  end

  test "keeps skipped videos skipped and keeps the scan depth of download cutoffs" do
    migration = Pinchflat.Repo.Migrations.SeparateIndexAndDownloadCutoffs

    unless Code.ensure_loaded?(migration),
      do: Code.require_file("priv/repo/migrations/20261230210000_separate_index_and_download_cutoffs.exs")

    directory = Path.join(System.tmp_dir!(), "separate-cutoffs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    start_supervised!({FixtureRepo, database: Path.join(directory, "fixture.db")})
    on_exit(fn -> File.rm_rf!(directory) end)

    FixtureRepo.query!("""
    CREATE TABLE sources (id INTEGER PRIMARY KEY, collection_type TEXT, index_cutoff_date TEXT,
      download_cutoff_date TEXT, download_cutoff_days INTEGER)
    """)

    FixtureRepo.query!("""
    CREATE TABLE media_items (id INTEGER PRIMARY KEY, source_id INTEGER, uploaded_at TEXT,
      media_filepath TEXT, prevent_download INTEGER)
    """)

    FixtureRepo.query!("""
    INSERT INTO sources VALUES
      (1, 'channel', '2026-06-01', NULL, NULL),
      (2, 'channel', '2026-06-01', '2026-03-01', NULL),
      (3, 'channel', NULL, '2026-03-01', NULL),
      (4, 'channel', NULL, NULL, 10),
      (5, 'playlist', '2026-06-01', '2026-03-01', NULL)
    """)

    FixtureRepo.query!("""
    INSERT INTO media_items VALUES
      (1, 1, '2026-01-15T00:00:00Z', NULL, 0),
      (2, 1, '2026-06-01T00:00:00Z', NULL, 0),
      (3, 1, '2026-01-15T00:00:00Z', '/kept.mp4', 0),
      (4, 2, '2026-04-01T00:00:00Z', NULL, 0),
      (5, 2, '2026-01-15T00:00:00Z', NULL, 0),
      (6, 5, '2026-04-01T00:00:00Z', NULL, 0)
    """)

    version = 20_261_230_210_000
    assert [^version] = Ecto.Migrator.run(FixtureRepo, [{version, migration}], :up, step: 1)

    assert FixtureRepo.query!("SELECT id FROM media_items WHERE prevent_download = 1 ORDER BY id").rows == [[1], [4]]

    assert FixtureRepo.query!("SELECT index_cutoff_date FROM sources ORDER BY id").rows == [
             ["2026-06-01"],
             ["2026-06-01"],
             ["2026-03-01"],
             [Date.to_iso8601(Date.add(Date.utc_today(), -10))],
             ["2026-06-01"]
           ]
  end
end
