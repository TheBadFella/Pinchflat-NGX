defmodule Pinchflat.Database.TitleEpisodeMigrationPostgresTest do
  @moduledoc """
  Run in an isolated PostgreSQL database with --include migration_schema:
      docker compose -f docker/docker-compose.postgres.migrations.yml run --rm phx mix test --include migration_schema test/pinchflat/database/title_episode_migration_postgres_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :postgres_only
  @moduletag :migration_schema

  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures
  import Ecto.Query

  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source

  @migration {20_261_201_164_500, Pinchflat.Repo.Migrations.AddTitleEpisodeFieldsToSources}

  setup_all do
    unless Code.ensure_loaded?(Pinchflat.Repo.Migrations.AddTitleEpisodeFieldsToSources) do
      Code.require_file("priv/repo/migrations/20261201164500_add_title_episode_fields_to_sources.exs")
    end

    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual) end)
    :ok
  end

  test "migrates existing sources with nil title-episode fields and preserves output paths" do
    profile = media_profile_fixture(%{output_path_template: "Season 1/{{ title }}.{{ ext }}"})
    source = source_fixture(%{media_profile_id: profile.id})

    item =
      media_item_fixture(%{source_id: source.id, title: "Show - Episode 2301"})
      |> Repo.preload(source: :media_profile)

    expected_path = DownloadOptionBuilder.build_output_path_for(item)

    assert [20_261_201_164_500] = Ecto.Migrator.run(Repo, [@migration], :down, step: 1)

    try do
      %{rows: rows} =
        Repo.query!("""
        SELECT column_name FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'sources'
        """)

      col_names = Enum.map(rows, &hd/1)
      refute "episode_number_regex" in col_names
      refute "episode_season_block_size" in col_names
    after
      assert [20_261_201_164_500] = Ecto.Migrator.run(Repo, [@migration], :up, step: 1)
    end

    reloaded_source = Repo.get!(Source, source.id)
    assert is_nil(reloaded_source.episode_number_regex)
    assert is_nil(reloaded_source.episode_season_block_size)

    reloaded_item = Repo.preload(item, [source: :media_profile], force: true)
    assert DownloadOptionBuilder.build_output_path_for(reloaded_item) == expected_path

    on_exit(fn ->
      Repo.delete_all(from(m in MediaItem, where: m.source_id == ^source.id))
      Repo.delete_all(from(s in Source, where: s.id == ^source.id))
    end)
  end
end
