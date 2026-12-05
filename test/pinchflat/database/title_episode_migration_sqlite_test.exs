defmodule Pinchflat.Database.TitleEpisodeMigrationSqliteTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  @moduletag :sqlite_only

  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Sources.Source

  @source_fields_at_migration ~w(
    id media_profile_id custom_name collection_id collection_name collection_type download_subdirectory
    playlist_subfolders output_path_template_override output_path_template_shorts_override
    episode_number_regex episode_season_block_size
  )a

  defmodule FixtureRepo do
    use Ecto.Repo, otp_app: :pinchflat, adapter: Ecto.Adapters.SQLite3
  end

  test "migrates existing SQLite sources with nil title-episode fields and preserves output paths" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Pinchflat.Repo)
    directory = Path.join(System.tmp_dir!(), "title-episode-sqlite-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    load_extensions = Application.get_env(:pinchflat, Pinchflat.Repo, [])[:load_extensions] || []

    start_supervised!({FixtureRepo, database: Path.join(directory, "fixture.db"), load_extensions: load_extensions})

    on_exit(fn ->
      File.rm_rf!(directory)
    end)

    migrations_dir = Application.app_dir(:pinchflat, "priv/repo/migrations")
    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, to: 20_261_129_191_000)

    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    %{rows: [[profile_id]]} =
      FixtureRepo.query!(
        """
        INSERT INTO media_profiles (name, output_path_template, inserted_at, updated_at)
        VALUES ('Profile', 'Season 1/{{ title }}.{{ ext }}', ?, ?) RETURNING id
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

    assert [20_261_201_164_500] = Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, to: 20_261_201_164_500)
    # The preload below uses the current MediaProfile schema, so bring the fixture up to date first.
    Ecto.Migrator.run(FixtureRepo, migrations_dir, :up, all: true)

    source =
      from(s in Source, where: s.id == ^source_id, select: struct(s, ^@source_fields_at_migration))
      |> FixtureRepo.one!()
      |> FixtureRepo.preload(:media_profile)

    assert is_nil(source.episode_number_regex)
    assert is_nil(source.episode_season_block_size)

    item = %MediaItem{
      id: 1,
      title: "Show - Episode 2301",
      source_id: source_id,
      source: source
    }

    assert DownloadOptionBuilder.build_output_path_for(item) == "/tmp/test/media/Season 1/%(title)S.%(ext)S"
  end
end
