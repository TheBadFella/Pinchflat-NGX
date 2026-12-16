defmodule Pinchflat.Reconciliation.ChannelRenameTest do
  use Pinchflat.DataCase

  import Ecto.Query
  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Media
  alias Pinchflat.Metadata.MetadataFileHelpers
  alias Pinchflat.Metadata.SourceMetadataStorageWorker
  alias Pinchflat.Reconciliation
  alias Pinchflat.Reconciliation.PlanApplier
  alias Pinchflat.Reconciliation.ReconcilePlanItem
  alias Pinchflat.Reconciliation.ReconcileWorker
  alias Pinchflat.Repo

  test "local reconciliation moves existing downloads after the channel's metadata is refreshed" do
    root = Application.fetch_env!(:pinchflat, :media_directory)
    profile = media_profile_fixture(%{output_path_template: "/{{ channel }}/Season 2026/{{ title }}.{{ ext }}"})

    source =
      source_fixture(%{
        collection_type: :channel,
        collection_id: "UCrename",
        media_profile_id: profile.id,
        collection_name: "Old_Channel",
        custom_name: "Old_Channel",
        index_cutoff_date: ~D[2026-12-08]
      })

    old = downloaded(source, "first", "Old_Channel", root)

    stub(YtDlpRunnerMock, :run, fn
      _, :get_source_details, _, _, _ ->
        {:ok,
         Jason.encode!(%{
           channel: "OldChannel",
           channel_id: "UCrename",
           playlist_id: "UCrename",
           filename: Path.join([root, "OldChannel", "Season 2026", "first.mp4"])
         })}

      _, :get_source_metadata, _, _, _ ->
        {:ok, Jason.encode!(%{id: "UCrename", channel: "OldChannel", channel_id: "UCrename"})}

      _, :predict_filepath_from_metadata, opts, _, _ ->
        metadata = opts |> Keyword.fetch!(:load_info_json) |> File.read!() |> Jason.decode!()
        filename = Path.join([root, metadata["channel"], "Season 2026", metadata["title"] <> ".mp4"])
        {:ok, Jason.encode!(%{filename: filename})}
    end)

    assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
    {:ok, source} = Pinchflat.Sources.update_source(Repo.reload!(source), %{index_cutoff_date: ~D[2026-12-07]})
    new = downloaded(source, "second", "OldChannel", root)
    assert File.exists?(old.media_filepath)
    assert File.exists?(new.media_filepath)

    {:ok, plan} = Reconciliation.create_plan(%{source_id: source.id, mode: :local, status: :building})
    assert :ok = perform_job(ReconcileWorker, %{op: "build", plan_id: plan.id})
    plan = Repo.reload!(plan)
    assert plan.status == :ready
    target = Path.join([root, "OldChannel", "Season 2026", "first.mp4"])

    moves =
      Repo.all(
        from i in ReconcilePlanItem,
          where: i.reconcile_plan_id == ^plan.id and i.action == :move and i.attribute == "media"
      )

    assert [%{from_path: old_path, to_path: ^target}] = moves
    assert old_path == old.media_filepath
    assert {:ok, _} = PlanApplier.apply_plan(plan)
    assert File.read!(target) == "first media"
    refute File.exists?(old.media_filepath)
    assert Repo.reload!(old).media_filepath == target
    assert Repo.reload!(new).media_filepath == new.media_filepath
    assert File.read!(new.media_filepath) == "second media"
    assert Repo.reload!(old).uploaded_at == old.uploaded_at
    old = Repo.preload(old, :metadata)

    assert {:ok, %{"channel" => "Old_Channel"}} =
             MetadataFileHelpers.read_compressed_metadata(old.metadata.metadata_filepath)

    {:ok, again} = Reconciliation.create_plan(%{source_id: source.id, mode: :local, status: :building})
    assert :ok = perform_job(ReconcileWorker, %{op: "build", plan_id: again.id})
    assert Repo.reload!(again).move_count == 0
  end

  for {type, cached_id, item_id} <- [
        {:playlist, "UCrename", "UCrename"},
        {:channel, "UCdifferent", "UCrename"},
        {:channel, "UCrename", "UCother"}
      ] do
    test "does not rename #{type} items from #{item_id} using cached channel #{cached_id}" do
      type = unquote(type)
      source = source_fixture(%{collection_type: type, collection_id: "UCrename"})
      item = downloaded(source, "kept", "Original", Application.fetch_env!(:pinchflat, :media_directory))
      item = Repo.preload(item, :metadata)
      {:ok, metadata} = MetadataFileHelpers.read_compressed_metadata(item.metadata.metadata_filepath)
      MetadataFileHelpers.compress_and_store_metadata_for(item, Map.put(metadata, "channel_id", unquote(item_id)))

      cache =
        MetadataFileHelpers.compress_and_store_metadata_for(source, %{
          "channel" => "Renamed",
          "channel_id" => unquote(cached_id)
        })

      {:ok, _} =
        Pinchflat.Sources.update_source(Repo.preload(source, :metadata), %{metadata: %{metadata_filepath: cache}},
          run_post_commit_tasks: false
        )

      item = Repo.preload(item, [source: :media_profile], force: true)

      expect(YtDlpRunnerMock, :run, fn _, :predict_filepath_from_metadata, opts, _, _ ->
        info = opts |> Keyword.fetch!(:load_info_json) |> File.read!() |> Jason.decode!()
        assert info["channel"] == "Original"
        {:ok, Jason.encode!(%{filename: item.media_filepath})}
      end)

      assert {:ok, path} = Pinchflat.Reconciliation.PathPredictor.predict_media_filepath(item)
      assert path == item.media_filepath
    end
  end

  for invalid_cache <- [:missing, :damaged] do
    test "keeps the saved media channel when the source cache is #{invalid_cache}" do
      source = source_fixture(%{collection_type: :channel, collection_id: "UCrename"})
      item = downloaded(source, "kept", "Original", Application.fetch_env!(:pinchflat, :media_directory))

      cache =
        MetadataFileHelpers.compress_and_store_metadata_for(source, %{
          "channel" => "Renamed",
          "channel_id" => "UCrename"
        })

      {:ok, _} =
        Pinchflat.Sources.update_source(Repo.preload(source, :metadata), %{metadata: %{metadata_filepath: cache}},
          run_post_commit_tasks: false
        )

      if unquote(invalid_cache) == :missing, do: File.rm!(cache), else: File.write!(cache, "damaged")
      item = Repo.preload(item, [:metadata, source: :media_profile])

      expect(YtDlpRunnerMock, :run, fn _, :predict_filepath_from_metadata, opts, _, _ ->
        info = opts |> Keyword.fetch!(:load_info_json) |> File.read!() |> Jason.decode!()
        assert info["channel"] == "Original"
        {:ok, Jason.encode!(%{filename: item.media_filepath})}
      end)

      assert {:ok, _} = Pinchflat.Reconciliation.PathPredictor.predict_media_filepath(item)
    end
  end

  defp downloaded(source, title, channel, root) do
    path = Path.join([root, channel, "Season 2026", title <> ".mp4"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, title <> " media")

    item =
      media_item_fixture(%{
        source_id: source.id,
        media_id: title,
        title: title,
        media_filepath: path,
        media_downloaded_at: DateTime.utc_now(),
        uploaded_at: ~U[2026-12-08 00:00:00Z]
      })

    metadata =
      MetadataFileHelpers.compress_and_store_metadata_for(item, %{
        "id" => title,
        "title" => title,
        "channel" => channel,
        "channel_id" => "UCrename",
        "upload_date" => "20261208"
      })

    {:ok, item} =
      Media.update_media_item(Repo.preload(item, :metadata), %{
        metadata: %{metadata_filepath: metadata, thumbnail_filepath: thumbnail_filepath_fixture()}
      })

    item
  end
end
