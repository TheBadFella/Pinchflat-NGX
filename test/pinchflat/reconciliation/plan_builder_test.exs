defmodule Pinchflat.Reconciliation.PlanBuilderTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures
  import Pinchflat.ProfilesFixtures

  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.Reconciliation
  alias Pinchflat.Reconciliation.PlanBuilder
  alias Pinchflat.Reconciliation.ReconcilePlanItem
  alias Pinchflat.Metadata.MetadataFileHelpers

  test "plans Shorts media moves using the Shorts template" do
    item = downloaded_media_item(%{output_path_template_shorts: "Shorts/{{ title }}.{{ ext }}"})
    {:ok, item} = Media.update_media_item(item, %{short_form_content: true})
    plan = create_plan(item.source_id)
    target = "/tmp/test/media/Shorts/video.mp4"

    stub(YtDlpRunnerMock, :run, fn _, _, opts, _, _ ->
      assert opts[:output] == "/tmp/test/media/Shorts/%(title)S.%(ext)S"
      {:ok, ~s({"filename":"#{target}"})}
    end)

    assert {:ok, plan} = PlanBuilder.build_plan_items(plan)
    assert fetch_item(plan, :move, "media").to_path == target
  end

  describe "build_plan_items/1 (moves and deletes)" do
    test "plans a move when the predicted media path differs" do
      media_item = downloaded_media_item()
      plan = create_plan(media_item.source_id)
      target = new_target_path()

      stub_prediction(target)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      move = fetch_item(plan, :move, "media")
      assert move.from_path == media_item.media_filepath
      assert move.to_path == target
      assert plan.move_count >= 1
    end

    test "emits no move when the path already matches" do
      media_item = downloaded_media_item()
      plan = create_plan(media_item.source_id)

      stub_prediction(media_item.media_filepath)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      refute find_item(plan, :move, "media")
    end

    test "plans deletion of sidecars whose profile toggle is off" do
      # The fixture's profile has download_thumbnail/download_subs off, but the
      # attachment fixture puts a thumbnail and a subtitle on disk
      media_item = downloaded_media_item()
      plan = create_plan(media_item.source_id)

      stub_prediction(new_target_path())

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      assert fetch_item(plan, :delete, "thumbnail").from_path == media_item.thumbnail_filepath
      assert [["en", subtitle_path]] = media_item.subtitle_filepaths
      assert fetch_item(plan, :delete, "subtitle:en").from_path == subtitle_path
      assert plan.delete_count == 2
    end

    test "plans sidecar moves alongside the media file when toggles are on" do
      media_item = downloaded_media_item(%{download_thumbnail: true})
      plan = create_plan(media_item.source_id)
      target = new_target_path()

      stub_prediction(target)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      thumbnail_move = fetch_item(plan, :move, "thumbnail")
      assert thumbnail_move.from_path == media_item.thumbnail_filepath
      assert thumbnail_move.to_path == Path.rootname(target) <> ".jpg"
    end
  end

  describe "build_plan_items/1 (backfills and skips)" do
    test "plans an NFO backfill from stored metadata in local mode" do
      media_item = downloaded_media_item(%{download_nfo: true})
      plan = create_plan(media_item.source_id)
      target = new_target_path()

      stub_prediction(target)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      backfill = fetch_item(plan, :backfill, "nfo")
      assert backfill.to_path == Path.rootname(target) <> ".nfo"
    end

    test "skips network-needing backfills in local mode" do
      media_item = downloaded_media_item(%{download_thumbnail: true})
      # Remove the thumbnail from disk and the record so a backfill is needed
      File.rm!(media_item.thumbnail_filepath)
      {:ok, _} = Media.update_media_item(media_item, %{thumbnail_filepath: nil})
      plan = create_plan(media_item.source_id)

      stub_prediction(new_target_path())

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      skip = fetch_item(plan, :skip, "thumbnail")
      assert skip.detail =~ "Online"
    end

    test "plans network backfills in online mode" do
      media_item = downloaded_media_item(%{download_thumbnail: true})
      File.rm!(media_item.thumbnail_filepath)
      {:ok, _} = Media.update_media_item(media_item, %{thumbnail_filepath: nil})
      plan = create_plan(media_item.source_id, :online)
      target = new_target_path()

      stub_prediction(target)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      backfill = fetch_item(plan, :backfill, "thumbnail")
      assert backfill.to_path == Path.rootname(target) <> ".jpg"
    end

    test "plans thumbnail backfill extension from media profile format" do
      media_item = downloaded_media_item(%{download_thumbnail: true, thumbnail_format: :webp})
      File.rm!(media_item.thumbnail_filepath)
      {:ok, _} = Media.update_media_item(media_item, %{thumbnail_filepath: nil})
      plan = create_plan(media_item.source_id, :online)
      target = new_target_path()

      stub_prediction(target)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      backfill = fetch_item(plan, :backfill, "thumbnail")
      assert backfill.to_path == Path.rootname(target) <> ".webp"
    end

    test "plans wildcard thumbnail backfill extension for native format" do
      media_item = downloaded_media_item(%{download_thumbnail: true, thumbnail_format: :native})
      File.rm!(media_item.thumbnail_filepath)
      {:ok, _} = Media.update_media_item(media_item, %{thumbnail_filepath: nil})
      plan = create_plan(media_item.source_id, :online)
      target = new_target_path()

      stub_prediction(target)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      backfill = fetch_item(plan, :backfill, "thumbnail")
      assert backfill.to_path == Path.rootname(target) <> ".%(ext)s"
    end

    test "skips items without stored metadata in local mode" do
      media_item = media_item_fixture()
      plan = create_plan(media_item.source_id)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      skip = fetch_item(plan, :skip, "media")
      assert skip.detail =~ "No stored metadata"
      assert plan.skip_count == 1
    end

    test "skips items whose media file is missing on disk" do
      media_item = downloaded_media_item()
      File.rm!(media_item.media_filepath)
      plan = create_plan(media_item.source_id)

      stub_prediction(new_target_path())

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      skip = fetch_item(plan, :skip, "media")
      assert skip.detail =~ "Sync Files on Disk"
    end

    test "returns an error instead of crashing when a prediction task raises" do
      media_item = downloaded_media_item()
      plan = create_plan(media_item.source_id)

      stub(YtDlpRunnerMock, :run, fn _url, _action, _opts, _ot, _addl ->
        raise "prediction exploded"
      end)

      assert {:error, message} = PlanBuilder.build_plan_items(plan)
      assert message =~ "prediction exploded"
    end
  end

  describe "build_plan_items/1 (collisions)" do
    test "marks rows whose targets clash as collisions" do
      media_item = downloaded_media_item()
      _second_item = media_item_with_attachments(%{source_id: media_item.source_id}) |> add_stored_metadata()
      plan = create_plan(media_item.source_id)
      target = new_target_path()

      expect(YtDlpRunnerMock, :run, 2, fn _url, _action, _opts, _ot, _addl ->
        {:ok, ~s({"filename": "#{target}"})}
      end)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      collisions = list_items(plan, :collision, "media")
      assert length(collisions) == 2
      assert plan.collision_count >= 2
    end

    test "marks a move whose target already exists on disk as a collision" do
      media_item = downloaded_media_item()
      plan = create_plan(media_item.source_id)
      target = new_target_path()
      Pinchflat.Utils.FilesystemUtils.write_p!(target, "occupied by some other file")

      stub_prediction(target)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      collision = fetch_item(plan, :collision, "media")
      assert collision.to_path == target
      assert collision.detail =~ "already occupied"
      assert plan.collision_count == 1
    end

    test "marks a backfill whose target is occupied as a collision" do
      media_item = downloaded_media_item(%{download_nfo: true})
      plan = create_plan(media_item.source_id)
      target = new_target_path()
      # An unrelated file already sits where the NFO backfill would be written
      nfo_target = Path.rootname(target) <> ".nfo"
      Pinchflat.Utils.FilesystemUtils.write_p!(nfo_target, "someone else's nfo")

      stub_prediction(target)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      collision = fetch_item(plan, :collision, "nfo")
      assert collision.to_path == nfo_target
      refute find_item(plan, :backfill, "nfo")
    end
  end

  describe "build_plan_items/1 (:full mode)" do
    test "flags an audio-only profile whose file is still video, alongside the normal move plan" do
      media_item = downloaded_media_item(%{preferred_resolution: :audio})
      plan = create_plan(media_item.source_id, :full)
      target = new_target_path()

      stub_prediction(target)

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      row = fetch_item(plan, :redownload, "media")
      assert row.detail =~ "Audio Only"
      assert plan.redownload_count == 1
      # Full sync is "Online mode, plus" — the media still gets its normal move row
      move = fetch_item(plan, :move, "media")
      assert move.to_path == Path.rootname(target) <> Path.extname(media_item.media_filepath)
    end

    test "flags a container mismatch" do
      # The fixture file is .mp4; ask for .mkv
      media_item = downloaded_media_item(%{media_container: "mkv"})
      plan = create_plan(media_item.source_id, :full)

      stub_prediction(new_target_path())

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      row = fetch_item(plan, :redownload, "media")
      assert row.detail =~ "container"
      assert plan.redownload_count == 1
    end

    test "does not flag a file that already matches the profile" do
      # Default video profile with no container produces .mp4, and the fixture is .mp4
      media_item = downloaded_media_item()
      plan = create_plan(media_item.source_id, :full)

      stub_prediction(new_target_path())

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      refute find_item(plan, :redownload, "media")
      assert plan.redownload_count == 0
    end

    test "never flags re-downloads outside :full mode" do
      media_item = downloaded_media_item(%{preferred_resolution: :audio})
      plan = create_plan(media_item.source_id, :local)

      stub_prediction(new_target_path())

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      refute find_item(plan, :redownload, "media")
    end
  end

  describe "build_plan_items/1 (source-level artifacts)" do
    test "deletes leftover source artifacts when switching to a podcast profile" do
      profile = media_profile_fixture(%{podcast_enabled: true, preferred_resolution: :audio})
      source = source_fixture(%{media_profile_id: profile.id})

      series_dir =
        Path.join(Application.get_env(:pinchflat, :media_directory), "old-series-#{:rand.uniform(1_000_000)}")

      nfo = Path.join(series_dir, "tvshow.nfo")
      poster = Path.join(series_dir, "poster.jpg")
      fanart = Path.join(series_dir, "fanart.jpg")
      banner = Path.join(series_dir, "banner.jpg")
      Enum.each([nfo, poster, fanart, banner], &Pinchflat.Utils.FilesystemUtils.write_p!(&1, "x"))

      {:ok, _} =
        Pinchflat.Sources.update_source(
          source,
          %{
            series_directory: series_dir,
            nfo_filepath: nfo,
            poster_filepath: poster,
            fanart_filepath: fanart,
            banner_filepath: banner
          },
          run_post_commit_tasks: false
        )

      _media_item = media_item_with_attachments(%{source_id: source.id}) |> add_stored_metadata()
      plan = create_plan(source.id)

      stub_prediction(new_target_path())

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      assert fetch_item(plan, :delete, "source_nfo").from_path == nfo
      assert fetch_item(plan, :delete, "source_poster").from_path == poster
      assert fetch_item(plan, :delete, "source_fanart").from_path == fanart
      assert fetch_item(plan, :delete, "source_banner").from_path == banner
    end

    test "schedules a source-image refresh when recorded artwork is missing on disk (online mode)" do
      {source, poster, _fanart} = source_with_partial_artwork()
      _media_item = media_item_with_attachments(%{source_id: source.id}) |> add_stored_metadata()
      plan = create_plan(source.id, :online)

      stub_prediction(series_style_path())

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      # The refresh restores + relocates everything, so it supersedes per-image moves
      assert find_item(plan, :backfill, "source_images")
      refute find_item(plan, :move, "source_poster")
      assert File.exists?(poster)
    end

    test "in local mode, moves present artwork and skips the missing (no refresh)" do
      {source, _poster, _fanart} = source_with_partial_artwork()
      _media_item = media_item_with_attachments(%{source_id: source.id}) |> add_stored_metadata()
      plan = create_plan(source.id, :local)

      stub_prediction(series_style_path())

      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)

      refute find_item(plan, :backfill, "source_images")
      assert find_item(plan, :move, "source_poster")
      assert find_item(plan, :skip, "source_fanart")
    end

    @tag :tmp_dir
    test "shares series NFO and artwork without collision when a channel and video source belong to the same channel",
         %{tmp_dir: tmp_dir} do
      profile = media_profile_fixture(%{download_nfo: true, download_source_images: true})

      channel_source =
        source_fixture(%{
          media_profile_id: profile.id,
          collection_type: :channel,
          collection_id: "UCshared411",
          owner_channel_id: "UCshared411"
        })

      video_source =
        source_fixture(%{
          media_profile_id: profile.id,
          collection_type: :video,
          source_type: :video,
          collection_id: "vidshared411",
          owner_channel_id: "UCshared411",
          original_url: "https://www.youtube.com/watch?v=vidshared411"
        })

      ch_dir = Path.join(tmp_dir, "ch-old")
      vid_dir = Path.join(tmp_dir, "vid-old")
      ch_nfo = Path.join(ch_dir, "tvshow.nfo")
      ch_poster = Path.join(ch_dir, "poster.jpg")
      vid_nfo = Path.join(vid_dir, "tvshow.nfo")
      vid_poster = Path.join(vid_dir, "poster.jpg")
      Enum.each([ch_nfo, ch_poster, vid_nfo, vid_poster], &Pinchflat.Utils.FilesystemUtils.write_p!(&1, "x"))

      {:ok, channel_source} =
        Pinchflat.Sources.update_source(
          channel_source,
          %{series_directory: ch_dir, nfo_filepath: ch_nfo, poster_filepath: ch_poster},
          run_post_commit_tasks: false
        )

      {:ok, video_source} =
        Pinchflat.Sources.update_source(
          video_source,
          %{series_directory: vid_dir, nfo_filepath: vid_nfo, poster_filepath: vid_poster},
          run_post_commit_tasks: false
        )

      ch_item = media_item_with_attachments(%{source_id: channel_source.id}) |> add_stored_metadata()
      _vid_item = media_item_with_attachments(%{source_id: video_source.id}) |> add_stored_metadata()

      shared_series_dir = Path.join(tmp_dir, "Channel Name [UCshared411]")

      stub(YtDlpRunnerMock, :run, fn url, _action, _opts, _ot, _addl ->
        target =
          if String.contains?(url, ch_item.media_id) do
            Path.join([shared_series_dir, "Season 2024", "video-ch.mp4"])
          else
            Path.join([shared_series_dir, "Season 2024", "video-vid.mp4"])
          end

        {:ok, ~s({"filename": "#{target}"})}
      end)

      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :building})
      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)
      assert plan.collision_count == 0

      nfo_moves = list_items(plan, :move, "source_nfo")
      assert length(nfo_moves) == 1
      assert hd(nfo_moves).source_id == channel_source.id
      assert hd(nfo_moves).to_path == Path.join(shared_series_dir, "tvshow.nfo")

      nfo_skips = list_items(plan, :skip, "source_nfo")
      assert length(nfo_skips) == 1
      assert hd(nfo_skips).source_id == video_source.id
      assert hd(nfo_skips).detail == "Shared with source ##{channel_source.id}"

      poster_skips = list_items(plan, :skip, "source_poster")
      assert length(poster_skips) == 1
      assert hd(poster_skips).source_id == video_source.id
      assert hd(poster_skips).detail == "Shared with source ##{channel_source.id}"
    end

    for scope <- [:global, :single_source], resolution <- [:"1080p", :audio] do
      @tag :tmp_dir
      test "preserves shared artifacts when one profile disables them in #{scope} #{resolution} reconciliation", %{
        tmp_dir: dir
      } do
        on_profile = media_profile_fixture(%{download_nfo: true, download_source_images: true})

        off_profile =
          media_profile_fixture(%{
            preferred_resolution: unquote(resolution),
            download_nfo: false,
            download_source_images: false
          })

        nfo = Path.join(dir, "tvshow.nfo")
        poster = Path.join(dir, "poster.jpg")
        File.write!(nfo, "shared NFO")
        File.write!(poster, "shared poster")

        source =
          source_fixture(%{
            media_profile_id: off_profile.id,
            collection_type: :channel,
            collection_id: "UCshared",
            owner_channel_id: "UCshared",
            series_directory: dir,
            nfo_filepath: nfo,
            poster_filepath: poster
          })

        other =
          source_fixture(%{
            media_profile_id: on_profile.id,
            collection_type: :video,
            collection_id: "video-shared",
            owner_channel_id: "UCshared",
            series_directory: dir,
            nfo_filepath: nfo,
            poster_filepath: poster
          })

        item = media_item_with_attachments(%{source_id: source.id}) |> add_stored_metadata()
        media_item_with_attachments(%{source_id: other.id}) |> add_stored_metadata()

        stub(YtDlpRunnerMock, :run, fn url, _, _, _, _ ->
          name = if url == item.original_url, do: "one.mp4", else: "two.mp4"
          {:ok, Jason.encode!(%{filename: Path.join([dir, "Season 1", name])})}
        end)

        source_id = if unquote(scope) == :global, do: nil, else: source.id
        {:ok, plan} = Reconciliation.create_plan(%{source_id: source_id, mode: :local, status: :building})
        assert {:ok, plan} = PlanBuilder.build_plan_items(plan)
        refute Enum.any?(list_items(plan, :delete, "source_nfo"), &(&1.from_path == nfo))
        refute Enum.any?(list_items(plan, :delete, "source_poster"), &(&1.from_path == poster))
        assert {:ok, _} = Pinchflat.Reconciliation.PlanApplier.apply_plan(plan)
        assert File.read!(nfo) == "shared NFO"
        assert File.read!(poster) == "shared poster"
      end
    end

    @tag :tmp_dir
    test "still detects collisions when two different channels resolve to the same series directory",
         %{tmp_dir: tmp_dir} do
      profile = media_profile_fixture(%{download_nfo: true})

      source_a =
        source_fixture(%{
          media_profile_id: profile.id,
          collection_type: :channel,
          collection_id: "UCchanA",
          owner_channel_id: "UCchanA"
        })

      source_b =
        source_fixture(%{
          media_profile_id: profile.id,
          collection_type: :channel,
          collection_id: "UCchanB",
          owner_channel_id: "UCchanB"
        })

      nfo_a = Path.join([tmp_dir, "a", "tvshow.nfo"])
      nfo_b = Path.join([tmp_dir, "b", "tvshow.nfo"])
      Enum.each([nfo_a, nfo_b], &Pinchflat.Utils.FilesystemUtils.write_p!(&1, "x"))

      {:ok, _} =
        Pinchflat.Sources.update_source(
          source_a,
          %{series_directory: Path.join(tmp_dir, "a"), nfo_filepath: nfo_a},
          run_post_commit_tasks: false
        )

      {:ok, _} =
        Pinchflat.Sources.update_source(
          source_b,
          %{series_directory: Path.join(tmp_dir, "b"), nfo_filepath: nfo_b},
          run_post_commit_tasks: false
        )

      item_a = media_item_with_attachments(%{source_id: source_a.id}) |> add_stored_metadata()
      _item_b = media_item_with_attachments(%{source_id: source_b.id}) |> add_stored_metadata()

      stub(YtDlpRunnerMock, :run, fn url, _action, _opts, _ot, _addl ->
        target =
          if String.contains?(url, item_a.media_id) do
            Path.join([tmp_dir, "SharedFolder", "Season 1", "video-a.mp4"])
          else
            Path.join([tmp_dir, "SharedFolder", "Season 1", "video-b.mp4"])
          end

        {:ok, ~s({"filename": "#{target}"})}
      end)

      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :building})
      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)
      assert plan.collision_count == 2
      assert length(list_items(plan, :collision, "source_nfo")) == 2
    end

    @tag :tmp_dir
    test "moves an existing [NA] series directory's artwork and NFO into the real channel ID folder on apply",
         %{tmp_dir: tmp_dir} do
      profile = media_profile_fixture(%{download_nfo: true, download_source_images: true})

      source =
        source_fixture(%{
          media_profile_id: profile.id,
          collection_type: :channel,
          collection_id: "UCfixed411",
          owner_channel_id: "UCfixed411"
        })

      na_dir = Path.join(tmp_dir, "Channel Name [NA]")
      na_nfo = Path.join(na_dir, "tvshow.nfo")
      na_poster = Path.join(na_dir, "poster.jpg")
      Pinchflat.Utils.FilesystemUtils.write_p!(na_nfo, "<tvshow/>")
      Pinchflat.Utils.FilesystemUtils.write_p!(na_poster, "poster-bytes")

      {:ok, source} =
        Pinchflat.Sources.update_source(
          source,
          %{series_directory: na_dir, nfo_filepath: na_nfo, poster_filepath: na_poster},
          run_post_commit_tasks: false
        )

      _item = media_item_with_attachments(%{source_id: source.id}) |> add_stored_metadata()

      real_dir = Path.join(tmp_dir, "Channel Name [UCfixed411]")
      stub_prediction(Path.join([real_dir, "Season 2024", "video.mp4"]))

      plan = create_plan(source.id, :local)
      assert {:ok, plan} = PlanBuilder.build_plan_items(plan)
      assert plan.collision_count == 0

      assert fetch_item(plan, :move, "series_directory").to_path == real_dir
      assert fetch_item(plan, :move, "source_nfo").to_path == Path.join(real_dir, "tvshow.nfo")
      assert fetch_item(plan, :move, "source_poster").to_path == Path.join(real_dir, "poster.jpg")

      assert {:ok, _applied} = Pinchflat.Reconciliation.PlanApplier.apply_plan(plan)

      reloaded = Repo.reload!(source)
      assert reloaded.series_directory == real_dir
      assert reloaded.nfo_filepath == Path.join(real_dir, "tvshow.nfo")
      assert reloaded.poster_filepath == Path.join(real_dir, "poster.jpg")
      assert File.exists?(reloaded.nfo_filepath)
      assert File.exists?(reloaded.poster_filepath)
      refute File.exists?(na_nfo)
      refute File.exists?(na_poster)
    end
  end

  # A source with a present poster and a recorded-but-missing-on-disk fanart
  defp source_with_partial_artwork do
    profile = media_profile_fixture(%{download_source_images: true})
    source = source_fixture(%{media_profile_id: profile.id})

    series_dir =
      Path.join(Application.get_env(:pinchflat, :media_directory), "art-series-#{:rand.uniform(1_000_000)}")

    poster = Path.join(series_dir, "poster.jpg")
    fanart = Path.join(series_dir, "fanart.jpg")
    Pinchflat.Utils.FilesystemUtils.write_p!(poster, "x")

    {:ok, source} =
      Pinchflat.Sources.update_source(
        source,
        %{series_directory: series_dir, poster_filepath: poster, fanart_filepath: fanart},
        run_post_commit_tasks: false
      )

    {source, poster, fanart}
  end

  # A predicted media path with a Season folder so the series directory resolves
  defp series_style_path do
    Path.join([
      Application.get_env(:pinchflat, :media_directory),
      "Chan-#{:rand.uniform(1_000_000)}",
      "Season 1",
      "video.mp4"
    ])
  end

  defp downloaded_media_item(profile_attrs \\ %{}) do
    profile = media_profile_fixture(profile_attrs)
    source = source_fixture(%{media_profile_id: profile.id})

    media_item_with_attachments(%{source_id: source.id})
    |> add_stored_metadata()
  end

  defp add_stored_metadata(media_item) do
    media_item = Repo.preload(media_item, :metadata)

    metadata_filepath =
      MetadataFileHelpers.compress_and_store_metadata_for(media_item, %{
        "id" => media_item.media_id,
        "title" => media_item.title,
        "upload_date" => "20240101"
      })

    {:ok, media_item} =
      Media.update_media_item(media_item, %{
        metadata: %{metadata_filepath: metadata_filepath, thumbnail_filepath: media_item.thumbnail_filepath}
      })

    media_item
  end

  defp create_plan(source_id, mode \\ :local) do
    {:ok, plan} = Reconciliation.create_plan(%{mode: mode, source_id: source_id, status: :building})

    plan
  end

  defp new_target_path do
    Path.join([Application.get_env(:pinchflat, :media_directory), "new-home-#{:rand.uniform(1_000_000)}", "video.mp4"])
  end

  defp stub_prediction(target) do
    stub(YtDlpRunnerMock, :run, fn _url, _action, _opts, _ot, _addl ->
      {:ok, ~s({"filename": "#{target}"})}
    end)
  end

  defp fetch_item(plan, action, attribute) do
    item = find_item(plan, action, attribute)
    assert item, "expected a #{action}/#{attribute} plan item"
    item
  end

  defp find_item(plan, action, attribute) do
    Repo.one(
      from(rpi in ReconcilePlanItem,
        where: rpi.reconcile_plan_id == ^plan.id and rpi.action == ^action and rpi.attribute == ^attribute,
        limit: 1
      )
    )
  end

  defp list_items(plan, action, attribute) do
    Repo.all(
      from(rpi in ReconcilePlanItem,
        where: rpi.reconcile_plan_id == ^plan.id and rpi.action == ^action and rpi.attribute == ^attribute
      )
    )
  end
end
