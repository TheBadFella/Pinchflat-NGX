defmodule Pinchflat.Database.VersionRetentionMigrationPostgresTest do
  @moduledoc """
  Run in an isolated PostgreSQL database:
      mix test --include migration_schema test/pinchflat/database/version_retention_migration_postgres_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :postgres_only
  @moduletag :migration_schema

  import Ecto.Query
  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Media.MediaItem
  alias Pinchflat.MediaWatch.MediaWatch, as: Watch
  alias Pinchflat.MediaWatch.MediaWatchEvent, as: Event
  alias Pinchflat.Profiles.MediaProfile
  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source

  @migration {20_270_102_130_000, Pinchflat.Repo.Migrations.AddVersionRetentionPolicy}

  setup_all do
    unless Code.ensure_loaded?(Pinchflat.Repo.Migrations.AddVersionRetentionPolicy) do
      Code.require_file("priv/repo/migrations/20270102130000_add_version_retention_policy.exs")
    end

    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual) end)
    :ok
  end

  test "keeps existing rows and archives, marks chosen versions and constrains values" do
    profile = media_profile_fixture()
    source = source_fixture(%{media_profile_id: profile.id})
    [kept, chosen] = for _ <- 1..2, do: published_watch(source)

    Repo.insert!(%Event{
      media_watch_id: chosen.id,
      kind: "original_promoted",
      fingerprint: Ecto.UUID.generate(),
      observed_at: DateTime.truncate(DateTime.utc_now(), :second),
      delivery_state: "skipped"
    })

    on_exit(fn ->
      ids = [kept.id, chosen.id]
      Repo.delete_all(from(e in Event, where: e.media_watch_id in ^ids))
      Repo.delete_all(from(w in Watch, where: w.id in ^ids))
      Repo.delete_all(from(m in MediaItem, where: m.source_id == ^source.id))
      Repo.delete_all(from(s in Source, where: s.id == ^source.id))
      Repo.delete_all(from(p in MediaProfile, where: p.id == ^profile.id))
    end)

    assert [20_270_102_130_000] = Ecto.Migrator.run(Repo, [@migration], :down, step: 1)
    assert [20_270_102_130_000] = Ecto.Migrator.run(Repo, [@migration], :up, step: 1)

    assert Repo.reload!(profile).version_retention == :preserve_original
    assert Repo.reload!(source).version_retention == nil

    assert %{archive_state: "published", archive_kind: "original", original_manifest_path: "one/manifest.json"} =
             Repo.reload!(kept)

    assert Repo.reload!(chosen).archive_kind == "protected"

    for {table, column, id} <- [
          {"media_profiles", "version_retention", profile.id},
          {"sources", "version_retention", source.id},
          {"media_watches", "archive_kind", kept.id}
        ] do
      assert {:error, %{postgres: %{code: :check_violation}}} =
               Repo.query("UPDATE #{table} SET #{column} = 'other' WHERE id = $1", [id])
    end
  end

  defp published_watch(source) do
    item = media_item_fixture(%{source_id: source.id})
    now = DateTime.truncate(DateTime.utc_now(), :second)

    Repo.insert!(%Watch{
      media_item_id: item.id,
      media_item_uuid: item.uuid,
      media_id: item.media_id,
      started_at: now,
      ends_at: DateTime.add(now, 14, :day),
      next_check_at: now,
      archive_state: "published",
      original_manifest_path: "one/manifest.json"
    })
  end
end
