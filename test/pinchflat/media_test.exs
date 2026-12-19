defmodule Pinchflat.MediaTest do
  use Pinchflat.DataCase

  import Pinchflat.TasksFixtures
  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Media
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Media.MediaQuery
  alias Pinchflat.Metadata.MetadataFileHelpers

  alias Pinchflat.YtDlp.Media, as: YtDlpMedia

  @invalid_attrs %{title: nil, media_id: nil, media_filepath: nil}

  describe "schema" do
    test "media_metadata is deleted when media_item is deleted" do
      media_item =
        media_item_fixture(%{metadata: %{metadata_filepath: "/metadata.json.gz", thumbnail_filepath: "/thumbnail.jpg"}})

      metadata = media_item.metadata
      assert {:ok, %MediaItem{}} = Media.delete_media_item(media_item)

      assert_raise Ecto.NoResultsError, fn ->
        Repo.reload!(metadata)
      end
    end

    test "can be JSON encoded without error" do
      media_item = media_item_fixture()

      assert {:ok, _} = Phoenix.json_library().encode(media_item)
    end

    test "serializes availability as a nullable API field" do
      media_item = media_item_fixture(%{availability: :public})
      encoded_media_item = media_item |> Phoenix.json_library().encode!() |> Phoenix.json_library().decode!()

      assert encoded_media_item["availability"] == "public"
    end
  end

  describe "list_media_items/0" do
    test "it returns all media_items" do
      media_item = media_item_fixture()
      assert Media.list_media_items() == [media_item]
    end
  end

  describe "source_media_statistics/1" do
    test "counts each source media item in one mutually exclusive bucket" do
      media_profile = media_profile_fixture(%{shorts_behaviour: :exclude})
      source = source_fixture(%{media_profile_id: media_profile.id})

      _downloaded = media_item_fixture(%{source_id: source.id})
      _pending = media_item_fixture(%{source_id: source.id, media_filepath: nil})

      _failed =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          last_error: "Network is unreachable"
        })

      _prevented =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          prevent_download: true,
          download_prevented_reason: :manual
        })

      _unavailable =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          prevent_download: true,
          unavailable_at: now(),
          unavailable_reason: "Private video"
        })

      _filtered =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          short_form_content: true
        })

      assert Media.source_media_statistics(source) == %{
               downloaded: 1,
               pending: 1,
               failed: 1,
               prevented: 1,
               unavailable: 2
             }
    end

    test "uses precedence for legacy rows that match multiple predicates" do
      source = source_fixture()

      _downloaded_wins =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/video/legacy.mp4",
          last_error: "old error",
          prevent_download: true,
          unavailable_at: now(),
          culled_at: now()
        })

      _unavailable_wins =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          last_error: "Video unavailable",
          prevent_download: true,
          unavailable_at: now()
        })

      _failed_wins =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          last_error: "Permanent failure",
          error_type: :permanent,
          prevent_download: true,
          download_prevented_reason: :error
        })

      assert Media.source_media_statistics(source) == %{
               downloaded: 1,
               pending: 0,
               failed: 1,
               prevented: 0,
               unavailable: 1
             }
    end

    test "uses a bounded aggregate query set rather than one query per status" do
      source = source_fixture()

      for _index <- 1..8 do
        media_item_fixture(%{source_id: source.id, media_filepath: nil})
      end

      parent = self()
      handler_id = "source-media-statistics-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:pinchflat, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          send(parent, {:source_statistics_query, metadata.query})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert %{pending: 8} = Media.source_media_statistics(source)

      queries =
        Stream.repeatedly(fn ->
          receive do
            {:source_statistics_query, query} -> query
          after
            0 -> :done
          end
        end)
        |> Enum.take_while(&(&1 != :done))

      assert length(queries) == 2
    end
  end

  describe "list_upgradeable_media_items/0" do
    setup do
      media_profile = media_profile_fixture(%{redownload_delay_days: 4})
      source = source_fixture(%{media_profile_id: media_profile.id, inserted_at: now_minus(10, :days)})

      {:ok, %{media_profile: media_profile, source: source}}
    end

    test "returns media eligible for redownload", %{source: source} do
      media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(6, :days),
          media_downloaded_at: now_minus(5, :days)
        })

      assert Media.list_upgradeable_media_items() == [media_item]
    end

    test "returns media items that were downloaded in past but still meet redownload delay", %{source: source} do
      media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(20, :days),
          media_downloaded_at: now_minus(19, :days)
        })

      assert Media.list_upgradeable_media_items() == [media_item]
    end

    test "does not return media items without a media_downloaded_at", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(5, :days),
          media_downloaded_at: nil
        })

      assert Media.list_upgradeable_media_items() == []
    end

    test "does not return media items that are set to prevent download", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(5, :days),
          media_downloaded_at: now(),
          prevent_download: true
        })

      assert Media.list_upgradeable_media_items() == []
    end

    test "does not return media items that have been culled", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(5, :days),
          media_downloaded_at: now(),
          culled_at: now()
        })

      assert Media.list_upgradeable_media_items() == []
    end

    test "does not return media items before the download delay", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(3, :days),
          media_downloaded_at: now_minus(3, :days)
        })

      assert Media.list_upgradeable_media_items() == []
    end

    test "does not return media items that have already been redownloaded", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(5, :days),
          media_downloaded_at: now(),
          media_redownloaded_at: now()
        })

      assert Media.list_upgradeable_media_items() == []
    end

    test "does not return media items that were first downloaded well after the uploaded_at", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_downloaded_at: now(),
          uploaded_at: now_minus(20, :days)
        })

      assert Media.list_upgradeable_media_items() == []
    end

    test "does not return media items that were recently uploaded", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_downloaded_at: now(),
          uploaded_at: now_minus(2, :days)
        })

      assert Media.list_upgradeable_media_items() == []
    end

    test "does not return media items without a redownload delay" do
      media_profile = media_profile_fixture(%{redownload_delay_days: nil})
      source = source_fixture(%{media_profile_id: media_profile.id})

      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(6, :days),
          media_downloaded_at: now_minus(5, :days)
        })

      assert Media.list_upgradeable_media_items() == []
    end
  end

  describe "list_quality_check_due_media_items/1" do
    setup do
      media_profile = media_profile_fixture(%{quality_check_delay_minutes: 30})
      source = source_fixture(%{media_profile_id: media_profile.id, inserted_at: now_minus(10, :days)})

      {:ok, %{media_profile: media_profile, source: source}}
    end

    test "returns a fresh downloaded item past the 30-minute delay", %{source: source} do
      media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(45, :minutes),
          media_downloaded_at: now_minus(35, :minutes),
          quality_checked_at: nil
        })

      assert Media.list_quality_check_due_media_items() == [media_item]
    end

    test "excludes items before the configured 30-minute delay", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(45, :minutes),
          media_downloaded_at: now_minus(20, :minutes),
          quality_checked_at: nil
        })

      assert Media.list_quality_check_due_media_items() == []
    end

    test "excludes items when option is off (nil or 0)" do
      for delay <- [nil, 0] do
        profile = media_profile_fixture(%{quality_check_delay_minutes: delay})
        source = source_fixture(%{media_profile_id: profile.id})

        _item =
          media_item_fixture(%{
            source_id: source.id,
            uploaded_at: now_minus(45, :minutes),
            media_downloaded_at: now_minus(35, :minutes),
            quality_checked_at: nil
          })
      end

      assert Media.list_quality_check_due_media_items() == []
    end

    test "excludes items already checked", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(45, :minutes),
          media_downloaded_at: now_minus(35, :minutes),
          quality_checked_at: now_minus(5, :minutes)
        })

      assert Media.list_quality_check_due_media_items() == []
    end

    test "excludes items already redownloaded", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(45, :minutes),
          media_downloaded_at: now_minus(35, :minutes),
          media_redownloaded_at: now_minus(5, :minutes),
          quality_checked_at: nil
        })

      assert Media.list_quality_check_due_media_items() == []
    end

    test "excludes items with prevent_download", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(45, :minutes),
          media_downloaded_at: now_minus(35, :minutes),
          prevent_download: true,
          quality_checked_at: nil
        })

      assert Media.list_quality_check_due_media_items() == []
    end

    test "excludes items downloaded 5 days after publication", %{source: source} do
      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          uploaded_at: now_minus(6, :days),
          media_downloaded_at: now_minus(1, :days),
          quality_checked_at: nil
        })

      assert Media.list_quality_check_due_media_items() == []
    end
  end

  describe "list_pending_media_items_for/1" do
    test "it returns pending without a filepath for a given source" do
      source = source_fixture()
      other_source = source_fixture()
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      _other_media_item = media_item_fixture(%{source_id: other_source.id, media_filepath: nil})

      assert Media.list_pending_media_items_for(source) == [media_item]
    end

    test "it does not return media_items with media_filepath" do
      source = source_fixture()

      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/video/#{Faker.File.file_name(:video)}"
        })

      assert Media.list_pending_media_items_for(source) == []
    end
  end

  describe "list_pending_media_items_for/1 when testing downloaded state" do
    test "only media_items without a media_filepath are pending" do
      source = source_fixture()
      pending = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      downloaded = media_item_fixture(%{source_id: source.id, media_filepath: "/video/downloaded.mp4"})

      assert Media.list_pending_media_items_for(source) == [pending]
      assert Media.pending_download?(pending)
      refute Media.pending_download?(downloaded)
    end

    test "the schema stores an empty-string media_filepath as nil" do
      media_item = media_item_fixture(%{media_filepath: ""})

      assert media_item.media_filepath == nil
      assert Media.pending_download?(media_item)
    end

    test "an empty-string media_filepath stored directly is not pending" do
      source = source_fixture()
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil})

      {1, _} =
        Repo.update_all(from(mi in MediaItem, where: mi.id == ^media_item.id), set: [media_filepath: ""])

      refute Media.pending_download?(Repo.get!(MediaItem, media_item.id))
      assert Media.list_pending_media_items_for(source) == []
    end

    test "prevented and unavailable items without a media_filepath are still excluded" do
      source = source_fixture()
      pending = media_item_fixture(%{source_id: source.id, media_filepath: nil})

      _prevented = media_item_fixture(%{source_id: source.id, media_filepath: nil, prevent_download: true})

      _unavailable =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          prevent_download: true,
          unavailable_at: now()
        })

      _downloaded =
        media_item_fixture(%{source_id: source.id, media_filepath: "/video/downloaded.mp4", prevent_download: true})

      assert Media.list_pending_media_items_for(source) == [pending]
    end

    test "unavailable_at alone does not affect the downloaded check" do
      source = source_fixture()
      unavailable = media_item_fixture(%{source_id: source.id, media_filepath: nil, unavailable_at: now()})

      assert Media.list_pending_media_items_for(source) == [unavailable]
    end

    test "cutoff and title filters still apply to items without a media_filepath" do
      source =
        source_fixture(%{download_cutoff_date: now_minus(2, :days), title_filter_regex: "(?i)^KEEP$"})

      pending =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "keep",
          uploaded_at: now_minus(1, :day)
        })

      _before_cutoff =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "keep",
          uploaded_at: now_minus(3, :days)
        })

      _title_mismatch =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "drop",
          uploaded_at: now_minus(1, :day)
        })

      _downloaded =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/video/downloaded.mp4",
          title: "keep",
          uploaded_at: now_minus(1, :day)
        })

      assert Media.list_pending_media_items_for(source) == [pending]
    end
  end

  describe "list_pending_media_items_for/1 when testing shorts" do
    test "returns shorts and normal media when shorts_behaviour is :include" do
      source = source_fixture(%{media_profile_id: media_profile_fixture(%{shorts_behaviour: :include}).id})
      normal = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      short = media_item_fixture(%{source_id: source.id, media_filepath: nil, short_form_content: true})

      assert Media.list_pending_media_items_for(source) == [normal, short]
    end

    test "returns only shorts when shorts_behaviour is :only" do
      source = source_fixture(%{media_profile_id: media_profile_fixture(%{shorts_behaviour: :only}).id})
      _normal = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      short = media_item_fixture(%{source_id: source.id, media_filepath: nil, short_form_content: true})

      assert Media.list_pending_media_items_for(source) == [short]
    end

    test "returns only normal media when shorts_behaviour is :exclude" do
      source = source_fixture(%{media_profile_id: media_profile_fixture(%{shorts_behaviour: :exclude}).id})
      normal = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      _short = media_item_fixture(%{source_id: source.id, media_filepath: nil, short_form_content: true})

      assert Media.list_pending_media_items_for(source) == [normal]
    end
  end

  describe "list_pending_media_items_for/1 when testing livestreams" do
    test "returns livestreams and normal media when livestream_behaviour is :include" do
      source = source_fixture(%{media_profile_id: media_profile_fixture(%{livestream_behaviour: :include}).id})
      normal = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      livestream = media_item_fixture(%{source_id: source.id, media_filepath: nil, livestream: true})

      assert Media.list_pending_media_items_for(source) == [normal, livestream]
    end

    test "returns only livestreams when livestream_behaviour is :only" do
      source = source_fixture(%{media_profile_id: media_profile_fixture(%{livestream_behaviour: :only}).id})
      _normal = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      livestream = media_item_fixture(%{source_id: source.id, media_filepath: nil, livestream: true})

      assert Media.list_pending_media_items_for(source) == [livestream]
    end

    test "returns only normal media when livestream_behaviour is :exclude" do
      source = source_fixture(%{media_profile_id: media_profile_fixture(%{livestream_behaviour: :exclude}).id})
      normal = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      _livestream = media_item_fixture(%{source_id: source.id, media_filepath: nil, livestream: true})

      assert Media.list_pending_media_items_for(source) == [normal]
    end
  end

  describe "list_pending_media_items_for/1 when testing all format options" do
    test "returns livestreams, shorts, and normal media when behaviour is :include" do
      source =
        source_fixture(%{
          media_profile_id:
            media_profile_fixture(%{
              shorts_behaviour: :include,
              livestream_behaviour: :include
            }).id
        })

      normal = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      livestream = media_item_fixture(%{source_id: source.id, media_filepath: nil, livestream: true})
      short = media_item_fixture(%{source_id: source.id, media_filepath: nil, short_form_content: true})

      assert Media.list_pending_media_items_for(source) == [normal, livestream, short]
    end

    test "returns only livestreams and shorts when behaviour is :only" do
      source =
        source_fixture(%{
          media_profile_id:
            media_profile_fixture(%{
              shorts_behaviour: :only,
              livestream_behaviour: :only
            }).id
        })

      _normal = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      livestream = media_item_fixture(%{source_id: source.id, media_filepath: nil, livestream: true})
      short = media_item_fixture(%{source_id: source.id, media_filepath: nil, short_form_content: true})

      assert Media.list_pending_media_items_for(source) == [livestream, short]
    end

    test "returns only normal media when behaviour is :exclude" do
      source =
        source_fixture(%{
          media_profile_id:
            media_profile_fixture(%{
              shorts_behaviour: :exclude,
              livestream_behaviour: :exclude
            }).id
        })

      normal = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      _livestream = media_item_fixture(%{source_id: source.id, media_filepath: nil, livestream: true})
      _short = media_item_fixture(%{source_id: source.id, media_filepath: nil, short_form_content: true})

      assert Media.list_pending_media_items_for(source) == [normal]
    end

    test ":only and :exclude return the expected results" do
      source =
        source_fixture(%{
          media_profile_id:
            media_profile_fixture(%{
              shorts_behaviour: :only,
              livestream_behaviour: :exclude
            }).id
        })

      _normal = media_item_fixture(%{source_id: source.id, media_filepath: nil})
      _livestream = media_item_fixture(%{source_id: source.id, media_filepath: nil, livestream: true})
      short = media_item_fixture(%{source_id: source.id, media_filepath: nil, short_form_content: true})

      assert Media.list_pending_media_items_for(source) == [short]
    end
  end

  describe "list_pending_media_items_for/1 when testing cutoff dates" do
    test "does not return media items with an upload date before the cutoff date" do
      source = source_fixture(%{download_cutoff_date: now_minus(1, :day)})

      _old_media_item =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: now_minus(2, :days)})

      new_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: now()})

      assert Media.list_pending_media_items_for(source) == [new_media_item]
    end

    test "does not apply a cutoff if there is no cutoff date" do
      source = source_fixture(%{download_cutoff_date: nil})

      old_media_item =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: now_minus(2, :days)})

      new_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: now()})

      assert Media.list_pending_media_items_for(source) == [old_media_item, new_media_item]
    end
  end

  @rolling_cutoff_today ~D[2026-11-24]

  defp pending_ids_for(source, today) do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic(^MediaQuery.for_source(source) and ^MediaQuery.pending(today)))
    |> Repo.all()
    |> Enum.map(& &1.id)
  end

  defp deletable_ids_for(today) do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:source)
    |> where(^MediaQuery.deletable_based_on_source_cutoff(today))
    |> Repo.all()
    |> Enum.map(& &1.id)
  end

  describe "MediaQuery when testing a rolling download cutoff" do
    test "pending includes the boundary day and later uploads but excludes earlier ones" do
      source = source_fixture(%{download_cutoff_days: 30})

      outside =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          uploaded_at: ~U[2026-10-24 12:00:00Z]
        })

      boundary =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          uploaded_at: ~U[2026-10-25 12:00:00Z]
        })

      inside =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          uploaded_at: ~U[2026-10-26 12:00:00Z]
        })

      pending_ids = MapSet.new(pending_ids_for(source, @rolling_cutoff_today))

      assert pending_ids == MapSet.new([boundary.id, inside.id])
      refute MapSet.member?(pending_ids, outside.id)
    end

    test "cleanup deletes only unprotected downloads before the rolling boundary" do
      source = source_fixture(%{download_cutoff_days: 30})

      old_download =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/tmp/rolling-old.mp4",
          uploaded_at: ~U[2026-10-24 12:00:00Z]
        })

      boundary_download =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/tmp/rolling-boundary.mp4",
          uploaded_at: ~U[2026-10-25 12:00:00Z]
        })

      protected_download =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/tmp/rolling-protected.mp4",
          uploaded_at: ~U[2026-10-24 12:00:00Z],
          prevent_culling: true
        })

      watched_download =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/tmp/rolling-watched.mp4",
          uploaded_at: ~U[2026-10-24 12:00:00Z],
          watch_postprocessing_pending: true
        })

      deletable_ids = deletable_ids_for(@rolling_cutoff_today)

      assert old_download.id in deletable_ids
      refute boundary_download.id in deletable_ids
      refute protected_download.id in deletable_ids
      refute watched_download.id in deletable_ids
    end

    test "a fixed cutoff date keeps its previous behavior" do
      source = source_fixture(%{download_cutoff_date: ~D[2026-10-25]})

      outside_download =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/tmp/fixed-old.mp4",
          uploaded_at: ~U[2026-10-24 12:00:00Z]
        })

      boundary_pending =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          uploaded_at: ~U[2026-10-25 12:00:00Z]
        })

      inside_pending =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          uploaded_at: ~U[2026-10-26 12:00:00Z]
        })

      assert MapSet.new(pending_ids_for(source, @rolling_cutoff_today)) ==
               MapSet.new([boundary_pending.id, inside_pending.id])

      assert deletable_ids_for(@rolling_cutoff_today) == [outside_download.id]
    end

    test "no cutoff leaves every item pending and nothing deletable" do
      source = source_fixture(%{download_cutoff_date: nil, download_cutoff_days: nil})

      old_pending =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          uploaded_at: ~U[2026-01-01 12:00:00Z]
        })

      old_download =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/tmp/no-cutoff.mp4",
          uploaded_at: ~U[2026-01-01 12:00:00Z]
        })

      assert old_pending.id in pending_ids_for(source, @rolling_cutoff_today)
      refute old_download.id in deletable_ids_for(@rolling_cutoff_today)
      assert deletable_ids_for(@rolling_cutoff_today) == []
    end
  end

  describe "list_pending_media_items_for/1 when filtering descriptions" do
    test "matches across line breaks in a video description" do
      source = source_fixture(%{description_filter_regex: "(?i)^(?=.*eclipse anything we've ever seen before).*$"})

      match =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          description: "Channel intro\nThis will eclipse anything we've ever seen before.\nMore links below."
        })

      media_item_fixture(%{source_id: source.id, media_filepath: nil, description: "Channel intro\nAnother video."})

      assert Media.list_pending_media_items_for(source) == [match]
    end

    test "accepts a title match or a description match and excludes missing descriptions" do
      source =
        source_fixture(%{
          title_filter_regex: "^Keep$",
          description_filter_regex: "(?i)#cycling",
          text_filter_operator: :or
        })

      title_match =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Keep", description: nil})

      description_match =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "Other",
          description: "New #Cycling route"
        })

      media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Other", description: nil})
      media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Other", description: "Cooking"})

      assert Media.list_pending_media_items_for(source) == [title_match, description_match]

      {:ok, source} = Pinchflat.Sources.update_source(source, %{title_filter_regex: nil})
      assert Media.list_pending_media_items_for(source) == [description_match]
    end

    test "needs both filters to match with AND" do
      source =
        source_fixture(%{
          title_filter_regex: "(?i)elemental",
          description_filter_regex: "(?i)^(?!.*#warmae).*$",
          text_filter_operator: :and
        })

      match = media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Elemental", description: nil})
      media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Elemental", description: "Hi #warmae"})
      media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Other", description: "Cooking"})

      assert Media.list_pending_media_items_for(source) == [match]
    end

    test "ignores descriptions without a description filter" do
      source = source_fixture(%{title_filter_regex: "(?i)bike"})
      media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Other", description: "A bike"})

      assert Media.list_pending_media_items_for(source) == []
    end
  end

  describe "list_pending_media_items_for/1 when the title filter checks description hashtags" do
    test "matches a hashtag but not other description text, URL fragments or HTML entities" do
      source = source_fixture(%{title_filter_regex: "(?i)(?<!\\w)#?minecraft(?!\\w)", match_description_hashtags: true})

      hashtag_match =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "Episode 12",
          description: "Building a base today.\n#Minecraft #survival"
        })

      media_item_fixture(%{
        source_id: source.id,
        media_filepath: nil,
        title: "Episode 13",
        description: "No minecraft here. https://example.com/page#minecraft &#minecraft;"
      })

      media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Episode 14", description: nil})

      assert Media.list_pending_media_items_for(source) == [hashtag_match]
    end

    test "treats the title and hashtags as one text so builder exclusions still apply" do
      source =
        source_fixture(%{
          title_filter_regex: "(?i)^(?=.*(?:vlog))(?!.*(?:#shorts)).*$",
          match_description_hashtags: true
        })

      title_match =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Daily vlog", description: "#travel"})

      media_item_fixture(%{
        source_id: source.id,
        media_filepath: nil,
        title: "Daily vlog",
        description: "Quick #Shorts"
      })

      hashtag_match =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Other", description: "#vlog"})

      assert Media.list_pending_media_items_for(source) == [title_match, hashtag_match]
    end

    test "ignores hashtags while the option is off" do
      source = source_fixture(%{title_filter_regex: "(?i)minecraft"})
      media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Episode", description: "#minecraft"})

      assert Media.list_pending_media_items_for(source) == []
    end
  end

  describe "list_pending_media_items_for/1 when testing title regex" do
    test "returns only media items that match the title regex" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$"})

      matching_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "foo"})
      _non_matching_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "bar"})

      assert Media.list_pending_media_items_for(source) == [matching_media_item]
    end

    test "does not apply a regex if none is specified" do
      source = source_fixture(%{title_filter_regex: nil})

      media_item_one = media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "foo"})
      media_item_two = media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "bar"})

      assert Media.list_pending_media_items_for(source) == [media_item_one, media_item_two]
    end

    test "matches the translated title when title_language is set" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: "en"})

      matching_media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "bar",
          translated_title: "foo"
        })

      assert Media.list_pending_media_items_for(source) == [matching_media_item]
    end

    test "does not match the translated title when title_language is nil" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: nil})

      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "bar",
          translated_title: "foo"
        })

      assert Media.list_pending_media_items_for(source) == []
    end

    test "matches the original title when title_language is set" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: "en"})

      matching_media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "foo",
          translated_title: "bar"
        })

      assert Media.list_pending_media_items_for(source) == [matching_media_item]
    end

    test "matches the original title when title_language is nil" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: nil})

      matching_media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "foo",
          translated_title: "bar"
        })

      assert Media.list_pending_media_items_for(source) == [matching_media_item]
    end

    test "excludes items when neither the original nor translated title matches" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: "en"})

      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "bar",
          translated_title: "baz"
        })

      assert Media.list_pending_media_items_for(source) == []
    end

    test "does not match when translated_title is nil and the original title does not match" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: "en"})

      _media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "bar",
          translated_title: nil
        })

      assert Media.list_pending_media_items_for(source) == []
    end
  end

  describe "list_pending_media_items_for/1 when min and max durations" do
    test "returns media items that meet the min and max duration" do
      source = source_fixture(%{min_duration_seconds: 10, max_duration_seconds: 20})

      _short_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 5})
      normal_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 15})
      _long_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 25})

      assert Media.list_pending_media_items_for(source) == [normal_media_item]
    end

    test "does not apply a min duration if none is specified" do
      source = source_fixture(%{min_duration_seconds: nil, max_duration_seconds: 20})

      short_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 5})
      normal_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 15})
      _long_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 25})

      assert Media.list_pending_media_items_for(source) == [short_media_item, normal_media_item]
    end

    test "does not apply a max duration if none is specified" do
      source = source_fixture(%{min_duration_seconds: 10, max_duration_seconds: nil})

      _short_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 5})
      normal_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 15})
      long_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 25})

      assert Media.list_pending_media_items_for(source) == [normal_media_item, long_media_item]
    end

    test "does not apply a min or max duration if none are specified" do
      source = source_fixture(%{min_duration_seconds: nil, max_duration_seconds: nil})

      short_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 5})
      normal_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 15})
      long_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 25})

      assert Media.list_pending_media_items_for(source) == [short_media_item, normal_media_item, long_media_item]
    end
  end

  describe "list_pending_media_items_for/1 when testing the owner lock" do
    test "an item from another channel is not pending when the lock is on" do
      source = source_fixture(%{only_owner_uploads: true, owner_channel_id: "UC_owner"})

      foreign_media_item =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, channel_id: "UC_other"})

      assert Media.list_pending_media_items_for(source) == []
      refute Media.pending_download?(foreign_media_item)
    end

    test "an item from the owner's channel is pending when the lock is on" do
      source = source_fixture(%{only_owner_uploads: true, owner_channel_id: "UC_owner"})

      owned_media_item =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, channel_id: "UC_owner"})

      assert Media.list_pending_media_items_for(source) == [owned_media_item]
      assert Media.pending_download?(owned_media_item)
    end

    test "an item without a channel_id is pending when the lock is on" do
      source = source_fixture(%{only_owner_uploads: true, owner_channel_id: "UC_owner"})

      unclassified_media_item =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, channel_id: nil})

      assert Media.list_pending_media_items_for(source) == [unclassified_media_item]
      assert Media.pending_download?(unclassified_media_item)
    end

    test "an item is pending when the lock is on but the source has no owner_channel_id" do
      source = source_fixture(%{only_owner_uploads: true, owner_channel_id: nil})

      media_item =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, channel_id: "UC_other"})

      assert Media.list_pending_media_items_for(source) == [media_item]
      assert Media.pending_download?(media_item)
    end

    test "an item from another channel is pending when the lock is off" do
      source = source_fixture(%{only_owner_uploads: false, owner_channel_id: "UC_owner"})

      foreign_media_item =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, channel_id: "UC_other"})

      assert Media.list_pending_media_items_for(source) == [foreign_media_item]
      assert Media.pending_download?(foreign_media_item)
    end

    test "a newer item from another channel does not take a keep newest slot" do
      source = source_fixture(%{only_owner_uploads: true, owner_channel_id: "UC_owner", keep_newest_count: 1})

      _foreign_newer =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          channel_id: "UC_other",
          uploaded_at: ~U[2026-11-24 00:00:00Z]
        })

      owned_older =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          channel_id: "UC_owner",
          uploaded_at: ~U[2026-11-23 00:00:00Z]
        })

      assert Media.list_pending_media_items_for(source) == [owned_older]
    end
  end

  describe "list_pending_media_items_for/1 when testing keep newest count" do
    test "only the newest counted items are pending" do
      source = source_fixture(%{keep_newest_count: 3})

      _downloaded_23 =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/video/23.mp4",
          uploaded_at: ~U[2026-11-23 00:00:00Z]
        })

      _downloaded_22 =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/video/22.mp4",
          uploaded_at: ~U[2026-11-22 00:00:00Z]
        })

      pending_24 =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: ~U[2026-11-24 00:00:00Z]})

      _undownloaded_21 =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: ~U[2026-11-21 00:00:00Z]})

      _undownloaded_20 =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: ~U[2026-11-20 00:00:00Z]})

      assert Media.list_pending_media_items_for(source) == [pending_24]
    end

    test "breaks ties on uploaded_at by keeping the higher id" do
      source = source_fixture(%{keep_newest_count: 2})
      uploaded_at = ~U[2026-11-24 00:00:00Z]

      oldest = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: uploaded_at})
      middle = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: uploaded_at})
      newest = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: uploaded_at})

      assert Media.list_pending_media_items_for(source) == [middle, newest]
      refute Media.pending_download?(oldest)
    end

    # `media_items.uploaded_at` is NOT NULL, so a nil publication date cannot be
    # stored. The ranking predicate still treats nil as oldest to stay correct if
    # that constraint is ever relaxed, so assert the generated SQL carries the
    # NULLS LAST ordering and the higher-id tie-break rather than inserting data
    # the schema forbids.
    test "the ranking predicate treats a nil uploaded_at as oldest" do
      query =
        MediaQuery.new()
        |> MediaQuery.require_assoc(:media_profile)
        |> where(^MediaQuery.pending())

      {sql, _params} = Repo.to_sql(:all, query)

      assert sql =~ ~r/"uploaded_at" DESC NULLS LAST/
      assert sql =~ ~r/"id" DESC\) AS "rank"/
    end

    test "a prevent_culling item does not consume a slot in the limit" do
      source = source_fixture(%{keep_newest_count: 2})

      protected_culling =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          prevent_culling: true,
          uploaded_at: ~U[2026-11-24 00:00:00Z]
        })

      pending_23 =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: ~U[2026-11-23 00:00:00Z]})

      pending_22 =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: ~U[2026-11-22 00:00:00Z]})

      _outside_range =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: ~U[2026-11-21 00:00:00Z]})

      assert Media.list_pending_media_items_for(source) == [protected_culling, pending_23, pending_22]
    end

    test "a watch-protected item counts towards the limit" do
      source = source_fixture(%{keep_newest_count: 2})

      watch_protected =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          watch_enrollment_pending_at: now(),
          uploaded_at: ~U[2026-11-24 00:00:00Z]
        })

      pending_23 =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: ~U[2026-11-23 00:00:00Z]})

      _outside_range =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: ~U[2026-11-22 00:00:00Z]})

      assert Media.list_pending_media_items_for(source) == [watch_protected, pending_23]
    end

    test "a nil keep_newest_count does not restrict pending items" do
      source = source_fixture(%{keep_newest_count: nil})

      oldest = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: ~U[2026-11-20 00:00:00Z]})
      newest = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: ~U[2026-11-24 00:00:00Z]})

      assert Media.list_pending_media_items_for(source) == [oldest, newest]
    end
  end

  describe "list_pending_media_items_for/1 when testing download prevention" do
    test "returns only media items that are not prevented from downloading" do
      source = source_fixture()
      _prevented_media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, prevent_download: true})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, prevent_download: false})

      assert Media.list_pending_media_items_for(source) == [media_item]
    end
  end

  describe "list_pending_media_items_for/1 when testing availability policies" do
    test "groups public and unlisted media under the public policy" do
      source = source_fixture(%{download_public_media: false})
      _public = media_item_fixture(%{source_id: source.id, media_filepath: nil, availability: :public})
      _unlisted = media_item_fixture(%{source_id: source.id, media_filepath: nil, availability: :unlisted})
      unknown = media_item_fixture(%{source_id: source.id, media_filepath: nil, availability: nil})

      assert Media.list_pending_media_items_for(source) == [unknown]
    end

    test "groups subscriber-only, premium-only, and auth-required media under the members-only policy" do
      source = source_fixture(%{download_members_only_media: false})

      _subscriber_only =
        media_item_fixture(%{source_id: source.id, media_filepath: nil, availability: :subscriber_only})

      _premium_only = media_item_fixture(%{source_id: source.id, media_filepath: nil, availability: :premium_only})
      _needs_auth = media_item_fixture(%{source_id: source.id, media_filepath: nil, availability: :needs_auth})
      public = media_item_fixture(%{source_id: source.id, media_filepath: nil, availability: :public})

      assert Media.list_pending_media_items_for(source) == [public]
    end

    test "always blocks private media" do
      source = source_fixture()
      _private = media_item_fixture(%{source_id: source.id, media_filepath: nil, availability: :private})

      assert Media.list_pending_media_items_for(source) == []
    end

    test "does not block unknown or missing availability" do
      source = source_fixture(%{download_public_media: false, download_members_only_media: false})
      missing = media_item_fixture(%{source_id: source.id, media_filepath: nil, availability: nil})

      assert Media.list_pending_media_items_for(source) == [missing]
    end
  end

  describe "list_pending_media_items_for/1 when filtering by playlist mode" do
    alias Pinchflat.Sources.PlaylistMembership

    defp insert_membership!(source, media_id, playlist_id, position \\ 0) do
      Repo.insert!(%PlaylistMembership{
        source_id: source.id,
        media_id: media_id,
        playlist_id: playlist_id,
        playlist_title: playlist_id,
        position: position,
        entry_index: 0
      })
    end

    test "include mode downloads only videos in a selected playlist and skips unselected or playlistless videos" do
      source =
        source_fixture(%{excluded_playlist_ids: ["PLkeep"], playlist_filter_mode: :include})
        |> Ecto.Changeset.change(playlist_exclusions_synced: true)
        |> Repo.update!()

      included = media_item_fixture(%{source_id: source.id, media_id: "included", media_filepath: nil})
      both = media_item_fixture(%{source_id: source.id, media_id: "both", media_filepath: nil})
      other_playlist = media_item_fixture(%{source_id: source.id, media_id: "other", media_filepath: nil})
      _no_playlist = media_item_fixture(%{source_id: source.id, media_id: "none", media_filepath: nil})

      insert_membership!(source, included.media_id, "PLkeep")
      insert_membership!(source, both.media_id, "PLother", 0)
      insert_membership!(source, both.media_id, "PLkeep", 1)
      insert_membership!(source, other_playlist.media_id, "PLother")

      assert Media.list_pending_media_items_for(source) == [included, both]

      reasons =
        MediaQuery.new()
        |> MediaQuery.require_assoc(:media_profile)
        |> where(^MediaQuery.for_source(source))
        |> select([mi], %{media_id: mi.media_id})
        |> select_merge(^%{exclusion_reason: MediaQuery.exclusion_reason()})
        |> Repo.all()
        |> Map.new(&{&1.media_id, &1.exclusion_reason})

      assert reasons["other"] == "Not in selected playlists"
      assert reasons["none"] == "Not in selected playlists"
    end

    test "exclude mode skips videos in a selected playlist and keeps unselected or playlistless videos" do
      source =
        source_fixture(%{excluded_playlist_ids: ["PLskip"], playlist_filter_mode: :exclude})
        |> Ecto.Changeset.change(playlist_exclusions_synced: true)
        |> Repo.update!()

      skipped = media_item_fixture(%{source_id: source.id, media_id: "skipped", media_filepath: nil})
      other_playlist = media_item_fixture(%{source_id: source.id, media_id: "other", media_filepath: nil})
      no_playlist = media_item_fixture(%{source_id: source.id, media_id: "none", media_filepath: nil})

      insert_membership!(source, skipped.media_id, "PLskip")
      insert_membership!(source, other_playlist.media_id, "PLother")

      assert Media.list_pending_media_items_for(source) == [other_playlist, no_playlist]

      reason =
        MediaQuery.new()
        |> MediaQuery.require_assoc(:media_profile)
        |> where([mi], mi.id == ^skipped.id)
        |> select([mi], ^MediaQuery.exclusion_reason())
        |> Repo.one!()

      assert reason == "Excluded playlist"
    end

    test "holds downloads while playlist_exclusions_synced is false in include mode" do
      source = source_fixture(%{excluded_playlist_ids: ["PLkeep"], playlist_filter_mode: :include})
      included = media_item_fixture(%{source_id: source.id, media_id: "included", media_filepath: nil})
      insert_membership!(source, included.media_id, "PLkeep")

      refute source.playlist_exclusions_synced
      assert Media.list_pending_media_items_for(source) == []

      reason =
        MediaQuery.new()
        |> MediaQuery.require_assoc(:media_profile)
        |> where([mi], mi.id == ^included.id)
        |> select([mi], ^MediaQuery.exclusion_reason())
        |> Repo.one!()

      assert reason == "Selected playlists awaiting full index"
    end
  end

  describe "reconcile_availability_policy/2" do
    test "keeps a legacy prevented item blocked when provenance is unavailable" do
      source = source_fixture()

      legacy_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          availability: :public,
          prevent_download: true,
          download_prevented_reason: nil
        })

      assert {:ok, _} = Media.reconcile_availability_policy(source, legacy_item)

      reloaded_item = Repo.reload!(legacy_item)
      assert reloaded_item.prevent_download
      assert reloaded_item.download_prevented_reason == nil
    end
  end

  describe "list_failed_media_items/0 and list_failed_media_items_for/1" do
    test "returns pending items with a last_error" do
      source = source_fixture()
      other_source = source_fixture()
      failed = media_item_fixture(%{source_id: source.id, media_filepath: nil, last_error: "Network is unreachable"})
      _healthy = media_item_fixture(%{source_id: source.id, media_filepath: nil, last_error: nil})
      _other_failed = media_item_fixture(%{source_id: other_source.id, media_filepath: nil, last_error: "timeout"})

      assert Media.list_failed_media_items_for(source) == [failed]
      assert failed in Media.list_failed_media_items()
    end

    test "does not return downloaded items even if last_error is set" do
      source = source_fixture()

      _downloaded =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/video/#{Faker.File.file_name(:video)}",
          last_error: "old error"
        })

      assert Media.list_failed_media_items_for(source) == []
    end
  end

  describe "pending_download?/1" do
    test "returns true when the media hasn't been downloaded" do
      media_item = media_item_fixture(%{media_filepath: nil})

      assert Media.pending_download?(media_item)
    end

    test "returns false if the media has been downloaded" do
      media_item = media_item_fixture(%{media_filepath: "/video/#{Faker.File.file_name(:video)}"})

      refute Media.pending_download?(media_item)
    end

    test "returns false if the media hasn't been downloaded but the profile doesn't DL shorts" do
      source = source_fixture(%{media_profile_id: media_profile_fixture(%{shorts_behaviour: :exclude}).id})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, short_form_content: true})

      refute Media.pending_download?(media_item)
    end

    test "returns false if the media hasn't been downloaded but the profile doesn't DL livestreams" do
      source = source_fixture(%{media_profile_id: media_profile_fixture(%{livestream_behaviour: :exclude}).id})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, livestream: true})

      refute Media.pending_download?(media_item)
    end

    test "returns true if there is a cutoff date before the media's upload date" do
      source = source_fixture(%{download_cutoff_date: now_minus(2, :days)})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: now_minus(1, :day)})

      assert Media.pending_download?(media_item)
    end

    test "returns true if the cutoff date is equal to the upload date" do
      source = source_fixture(%{download_cutoff_date: now_minus(2, :days)})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: now_minus(2, :days)})

      assert Media.pending_download?(media_item)
    end

    test "returns false if there is a cutoff date after the media's upload date" do
      source = source_fixture(%{download_cutoff_date: now_minus(1, :day)})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: now_minus(2, :days)})

      refute Media.pending_download?(media_item)
    end

    test "returns true if there is no cutoff date" do
      source = source_fixture(%{download_cutoff_date: nil})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, uploaded_at: now_minus(1, :day)})

      assert Media.pending_download?(media_item)
    end

    test "returns true if the content matches the title regex" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$"})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "foo"})

      assert Media.pending_download?(media_item)
    end

    test "returns false if the content doesn't match the title regex" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$"})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "bar"})

      refute Media.pending_download?(media_item)
    end

    test "return true if there is no title regex" do
      source = source_fixture(%{title_filter_regex: nil})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "foo"})

      assert Media.pending_download?(media_item)
    end

    test "returns true if only the translated title matches and title_language is set" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: "en"})

      media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "bar",
          translated_title: "foo"
        })

      assert Media.pending_download?(media_item)
    end

    test "returns false if only the translated title matches and title_language is nil" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: nil})

      media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "bar",
          translated_title: "foo"
        })

      refute Media.pending_download?(media_item)
    end

    test "returns true if only the original title matches and title_language is set" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: "en"})

      media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "foo",
          translated_title: "bar"
        })

      assert Media.pending_download?(media_item)
    end

    test "returns true if only the original title matches and title_language is nil" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: nil})

      media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "foo",
          translated_title: "bar"
        })

      assert Media.pending_download?(media_item)
    end

    test "returns false if neither the original nor translated title matches" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: "en"})

      media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "bar",
          translated_title: "baz"
        })

      refute Media.pending_download?(media_item)
    end

    test "returns false when translated_title is nil and the original title does not match" do
      source = source_fixture(%{title_filter_regex: "(?i)^FOO$", title_language: "en"})

      media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: nil,
          title: "bar",
          translated_title: nil
        })

      refute Media.pending_download?(media_item)
    end

    test "returns true if the duration is between the min and max" do
      source = source_fixture(%{min_duration_seconds: 10, max_duration_seconds: 20})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 15})

      assert Media.pending_download?(media_item)
    end

    test "returns false if the duration is below the min" do
      source = source_fixture(%{min_duration_seconds: 10, max_duration_seconds: 20})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 5})

      refute Media.pending_download?(media_item)
    end

    test "returns false if the duration is above the max" do
      source = source_fixture(%{min_duration_seconds: 10, max_duration_seconds: 20})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 25})

      refute Media.pending_download?(media_item)
    end

    test "returns true if there is no min or max duration" do
      source = source_fixture(%{min_duration_seconds: nil, max_duration_seconds: nil})
      media_item = media_item_fixture(%{source_id: source.id, media_filepath: nil, duration_seconds: 15})

      assert Media.pending_download?(media_item)
    end

    test "returns true if the media item is not prevented from downloading" do
      media_item = media_item_fixture(%{media_filepath: nil, prevent_download: false})

      assert Media.pending_download?(media_item)
    end

    test "returns false if the media item is prevented from downloading" do
      media_item = media_item_fixture(%{media_filepath: nil, prevent_download: true})

      refute Media.pending_download?(media_item)
    end
  end

  describe "search/1" do
    setup do
      media_item =
        media_item_fixture(%{
          title: "The quick brown fox",
          description: "jumps over the lazy dog"
        })

      {:ok, %{media_item_id: media_item.id}}
    end

    test "searches based on title", %{media_item_id: media_item_id} do
      assert [%{id: ^media_item_id}] = Media.search("quick")
    end

    test "searches based on description", %{media_item_id: media_item_id} do
      assert [%{id: ^media_item_id}] = Media.search("lazy")
    end

    test "adds a matching_search_term attribute with the relevant text" do
      assert [res] = Media.search("quick")
      assert String.contains?(res.matching_search_term, "The [PF_HIGHLIGHT]quick[/PF_HIGHLIGHT] brown fox")
    end

    test "doesn't set matching_search_term to nil if one of the attributes we search on is null" do
      media_item_fixture(%{title: "foobar baz", description: nil})

      assert [%{matching_search_term: matching_search_term}] = Media.search("baz")
      refute is_nil(matching_search_term)
    end

    test "optionally lets you specify a limit" do
      media_item_fixture(%{title: "The small gray dog"})

      assert [_] = Media.search("dog", limit: 1)
    end

    test "returns an empty list when the search term is blank" do
      assert [] = Media.search("")
    end

    test "returns an empty list when the search term is nil" do
      assert [] = Media.search(nil)
    end

    test "doesn't blow up if there's an apostrophe or quotes in the search term" do
      assert [] = Media.search("don't expl'ode")
      assert [] = Media.search(~s(dont expl"o"de))
      assert [] = Media.search(~s(dont explo"de))
    end

    test "doesn't blow up if there is a trailing operand" do
      assert [] = Media.search("foo OR")
      assert [] = Media.search("foo AND")
    end
  end

  describe "get_media_item!/1" do
    test "it returns the media_item with given id" do
      media_item = media_item_fixture()
      assert Media.get_media_item!(media_item.id) == media_item
    end
  end

  describe "create_media_item/1" do
    test "creating with valid data creates a media_item" do
      valid_attrs = %{
        media_id: Faker.String.base64(12),
        title: Faker.Commerce.product_name(),
        media_filepath: "/video/#{Faker.File.file_name(:video)}",
        source_id: source_fixture().id,
        original_url: "https://www.youtube.com/channel/#{Faker.String.base64(12)}",
        uploaded_at: now()
      }

      assert {:ok, %MediaItem{} = media_item} = Media.create_media_item(valid_attrs)

      assert media_item.title == valid_attrs.title
      assert media_item.media_id == valid_attrs.media_id
      assert media_item.media_filepath == valid_attrs.media_filepath
    end

    test "automatically sets the UUID" do
      valid_attrs = %{
        media_id: Faker.String.base64(12),
        title: Faker.Commerce.product_name(),
        media_filepath: "/video/#{Faker.File.file_name(:video)}",
        source_id: source_fixture().id,
        original_url: "https://www.youtube.com/channel/#{Faker.String.base64(12)}",
        uploaded_at: now()
      }

      assert {:ok, %MediaItem{} = media_item} = Media.create_media_item(valid_attrs)

      assert String.length(media_item.uuid) == 36
    end

    test "UUID is not writable by the user" do
      valid_attrs = %{
        media_id: Faker.String.base64(12),
        title: Faker.Commerce.product_name(),
        media_filepath: "/video/#{Faker.File.file_name(:video)}",
        source_id: source_fixture().id,
        original_url: "https://www.youtube.com/channel/#{Faker.String.base64(12)}",
        uploaded_at: now(),
        uuid: "some-uuid"
      }

      assert {:ok, %MediaItem{} = media_item} = Media.create_media_item(valid_attrs)

      assert String.length(media_item.uuid) == 36
    end

    test "creating with invalid data returns error changeset" do
      assert {:error, %Ecto.Changeset{}} = Media.create_media_item(@invalid_attrs)
    end
  end

  describe "create_media_item_from_backend_attrs/2" do
    test "creates a media item for a given source and attributes" do
      source = source_fixture()

      media_attrs =
        media_attributes_return_fixture()
        |> Phoenix.json_library().decode!()
        |> YtDlpMedia.response_to_struct()

      assert {:ok, %MediaItem{} = media_item} = Media.create_media_item_from_backend_attrs(source, media_attrs)

      assert media_item.source_id == source.id
      assert media_item.title == media_attrs.title
      assert media_item.media_id == media_attrs.media_id
      assert media_item.original_url == media_attrs.original_url
      assert media_item.description == media_attrs.description
    end

    test "persists every known availability value" do
      source = source_fixture()

      Enum.each(
        [
          {"public", :public},
          {"unlisted", :unlisted},
          {"subscriber_only", :subscriber_only},
          {"premium_only", :premium_only},
          {"needs_auth", :needs_auth},
          {"private", :private}
        ],
        fn {raw_value, expected_value} ->
          media_attrs =
            media_attributes_return_fixture(%{"id" => "video-#{raw_value}", availability: raw_value})
            |> Phoenix.json_library().decode!()
            |> YtDlpMedia.response_to_struct()

          assert {:ok, media_item} = Media.create_media_item_from_backend_attrs(source, media_attrs)
          assert media_item.availability == expected_value
        end
      )
    end

    test "does not erase a known availability when a later response is missing or unknown" do
      source = source_fixture()

      known_attrs =
        media_attributes_return_fixture(%{availability: "public"})
        |> Phoenix.json_library().decode!()
        |> YtDlpMedia.response_to_struct()

      assert {:ok, %MediaItem{availability: :public}} =
               Media.create_media_item_from_backend_attrs(source, known_attrs)

      missing_attrs =
        media_attributes_return_fixture()
        |> Phoenix.json_library().decode!()
        |> YtDlpMedia.response_to_struct()

      assert missing_attrs.availability == nil

      assert {:ok, %MediaItem{availability: :public}} =
               Media.create_media_item_from_backend_attrs(source, missing_attrs)

      unknown_attrs =
        media_attributes_return_fixture(%{availability: "future_visibility"})
        |> Phoenix.json_library().decode!()
        |> YtDlpMedia.response_to_struct()

      assert unknown_attrs.availability == nil

      assert {:ok, %MediaItem{availability: :public}} =
               Media.create_media_item_from_backend_attrs(source, unknown_attrs)
    end

    test "updates a changed known availability value when re-indexed" do
      source = source_fixture()

      known_attrs =
        media_attributes_return_fixture(%{"availability" => "public"})
        |> Phoenix.json_library().decode!()
        |> YtDlpMedia.response_to_struct()

      changed_attrs = %YtDlpMedia{known_attrs | availability: :unlisted}

      assert {:ok, media_item} = Media.create_media_item_from_backend_attrs(source, known_attrs)
      assert {:ok, updated_media_item} = Media.create_media_item_from_backend_attrs(source, changed_attrs)
      assert updated_media_item.id == media_item.id
      assert Repo.reload!(updated_media_item).availability == :unlisted
    end

    test "updates the media item if it already exists" do
      source = source_fixture()

      media_attrs =
        media_attributes_return_fixture()
        |> Phoenix.json_library().decode!()
        |> YtDlpMedia.response_to_struct()

      different_attrs = %YtDlpMedia{media_attrs | title: "Different title"}

      assert {:ok, %MediaItem{} = media_item_1} = Media.create_media_item_from_backend_attrs(source, media_attrs)
      assert {:ok, %MediaItem{} = media_item_2} = Media.create_media_item_from_backend_attrs(source, different_attrs)

      assert media_item_1.id == media_item_2.id
      assert Repo.reload(media_item_2).title == different_attrs.title
    end

    test "doesn't update fields like playlist_index" do
      source = source_fixture()

      media_attrs =
        media_attributes_return_fixture()
        |> Phoenix.json_library().decode!()
        |> Map.put("playlist_index", 1)
        |> YtDlpMedia.response_to_struct()

      different_attrs = %YtDlpMedia{media_attrs | playlist_index: 9999}

      assert {:ok, %MediaItem{} = _media_item_1} = Media.create_media_item_from_backend_attrs(source, media_attrs)
      assert {:ok, %MediaItem{} = media_item_2} = Media.create_media_item_from_backend_attrs(source, different_attrs)

      assert Repo.reload(media_item_2).playlist_index == media_attrs.playlist_index
    end

    test "doesn't recalculate upload_date_index when updating an existing media item" do
      source = source_fixture(%{collection_type: :channel})

      media_attrs =
        media_attributes_return_fixture()
        |> Phoenix.json_library().decode!()
        |> YtDlpMedia.response_to_struct()

      different_media_attrs =
        %YtDlpMedia{
          media_attrs
          | media_id: "different-media-id",
            title: "Different media item"
        }

      assert {:ok, %MediaItem{} = media_item_1} = Media.create_media_item_from_backend_attrs(source, media_attrs)

      assert {:ok, %MediaItem{} = _media_item_2} =
               Media.create_media_item_from_backend_attrs(source, different_media_attrs)

      updated_media_attrs = %YtDlpMedia{media_attrs | title: "Updated title"}

      assert {:ok, %MediaItem{} = updated_media_item} =
               Media.create_media_item_from_backend_attrs(source, updated_media_attrs)

      assert media_item_1.id == updated_media_item.id
      assert Repo.reload!(updated_media_item).upload_date_index == 99
    end

    test "defaults new playlist items to prevent_download in manual selection mode" do
      source = source_fixture(%{collection_type: :playlist, selection_mode: :manual})

      media_attrs =
        media_attributes_return_fixture()
        |> Phoenix.json_library().decode!()
        |> YtDlpMedia.response_to_struct()

      assert {:ok, %MediaItem{} = media_item} = Media.create_media_item_from_backend_attrs(source, media_attrs)
      assert media_item.prevent_download
      assert media_item.download_prevented_reason == :manual
    end

    test "does not re-apply prevent_download on updates to existing media items" do
      source = source_fixture(%{collection_type: :playlist, selection_mode: :manual})

      media_attrs =
        media_attributes_return_fixture()
        |> Phoenix.json_library().decode!()
        |> YtDlpMedia.response_to_struct()

      {:ok, media_item} = Media.create_media_item_from_backend_attrs(source, media_attrs)
      {:ok, _} = Media.update_media_item(media_item, %{prevent_download: false})

      updated_attrs = %YtDlpMedia{media_attrs | title: "Updated title"}

      assert {:ok, %MediaItem{} = updated_media_item} =
               Media.create_media_item_from_backend_attrs(source, updated_attrs)

      refute Repo.reload!(updated_media_item).prevent_download
    end
  end

  describe "update_media_item/2" do
    test "updating with valid data updates the media_item" do
      media_item = media_item_fixture()

      update_attrs = %{
        media_id: Faker.String.base64(12),
        title: Faker.Commerce.product_name(),
        media_filepath: "/video/#{Faker.File.file_name(:video)}",
        source_id: source_fixture().id
      }

      assert {:ok, %MediaItem{} = media_item} = Media.update_media_item(media_item, update_attrs)
      assert media_item.title == update_attrs.title
      assert media_item.media_id == update_attrs.media_id
      assert media_item.media_filepath == update_attrs.media_filepath
    end

    test "updating strips playlist_index from the provided attrs" do
      media_item = media_item_fixture(playlist_index: 5)

      update_attrs = %{
        media_id: Faker.String.base64(12),
        title: Faker.Commerce.product_name(),
        media_filepath: "/video/#{Faker.File.file_name(:video)}",
        source_id: source_fixture().id,
        playlist_index: 1
      }

      assert {:ok, %MediaItem{} = media_item} = Media.update_media_item(media_item, update_attrs)
      assert media_item.playlist_index == 5
    end

    test "updating with invalid data returns error changeset" do
      media_item = media_item_fixture()
      assert {:error, %Ecto.Changeset{}} = Media.update_media_item(media_item, @invalid_attrs)
      assert media_item == Media.get_media_item!(media_item.id)
    end
  end

  describe "delete_media_item/2" do
    test "deletion deletes the media_item" do
      media_item = media_item_fixture()
      assert {:ok, %MediaItem{}} = Media.delete_media_item(media_item)
      assert_raise Ecto.NoResultsError, fn -> Media.get_media_item!(media_item.id) end
    end

    test "it also deletes attached tasks" do
      media_item = media_item_fixture()
      task = task_fixture(%{media_item_id: media_item.id})

      assert {:ok, %MediaItem{}} = Media.delete_media_item(media_item)
      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(task) end
    end

    test "does not delete the media_item's files by default" do
      media_item = media_item_with_attachments()

      assert {:ok, _} = Media.delete_media_item(media_item)
      assert File.exists?(media_item.media_filepath)
    end

    test "does delete the media item's metadata files" do
      stub(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""} end)
      media_item = Repo.preload(media_item_with_attachments(), [:metadata, :source])

      update_attrs = %{
        metadata: %{
          metadata_filepath: MetadataFileHelpers.compress_and_store_metadata_for(media_item, %{}),
          thumbnail_filepath: MetadataFileHelpers.download_and_store_thumbnail_for(media_item)
        }
      }

      {:ok, updated_media_item} = Media.update_media_item(media_item, update_attrs)

      assert {:ok, _} = Media.delete_media_item(updated_media_item)
      refute File.exists?(updated_media_item.metadata.metadata_filepath)
    end
  end

  describe "delete_media_item/2 when testing file deletion" do
    setup do
      stub(UserScriptRunnerMock, :run, fn _event_type, _data -> {:ok, "", 0} end)

      :ok
    end

    test "deletes the media item's files" do
      media_item = media_item_with_attachments()

      assert {:ok, _} = Media.delete_media_item(media_item, delete_files: true)
      refute File.exists?(media_item.media_filepath)
    end

    test "deletes the media item's metadata files" do
      stub(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""} end)
      media_item = Repo.preload(media_item_with_attachments(), [:metadata, :source])

      update_attrs = %{
        metadata: %{
          metadata_filepath: MetadataFileHelpers.compress_and_store_metadata_for(media_item, %{}),
          thumbnail_filepath: MetadataFileHelpers.download_and_store_thumbnail_for(media_item)
        }
      }

      {:ok, updated_media_item} = Media.update_media_item(media_item, update_attrs)

      assert {:ok, _} = Media.delete_media_item(updated_media_item, delete_files: true)
      refute File.exists?(updated_media_item.metadata.metadata_filepath)
    end

    test "deletion deletes the media_item" do
      media_item = media_item_fixture()
      assert {:ok, %MediaItem{}} = Media.delete_media_item(media_item, delete_files: true)
      assert_raise Ecto.NoResultsError, fn -> Media.get_media_item!(media_item.id) end
    end

    test "deletes the parent folder if it is empty" do
      media_item = media_item_with_attachments()
      root_directory = Path.dirname(media_item.media_filepath)

      assert {:ok, _} = Media.delete_media_item(media_item, delete_files: true)
      refute File.exists?(root_directory)
    end

    test "does not delete the parent folder if it is not empty" do
      media_item = media_item_with_attachments()
      root_directory = Path.dirname(media_item.media_filepath)
      File.touch(Path.join([root_directory, "test.txt"]))

      assert {:ok, _} = Media.delete_media_item(media_item, delete_files: true)
      assert File.exists?(root_directory)

      :ok = File.rm(Path.join([root_directory, "test.txt"]))
      :ok = File.rmdir(root_directory)
    end

    test "calls the user script runner" do
      media_item = media_item_with_attachments()

      expect(UserScriptRunnerMock, :run, fn :media_deleted, data ->
        assert data.id == media_item.id

        {:ok, "", 0}
      end)

      assert {:ok, _} = Media.delete_media_item(media_item, delete_files: true)
    end
  end

  describe "delete_media_files/2" do
    setup do
      stub(UserScriptRunnerMock, :run, fn _event_type, _data -> {:ok, "", 0} end)

      :ok
    end

    test "does not delete the media_item" do
      media_item = media_item_fixture()

      assert {:ok, %MediaItem{}} = Media.delete_media_files(media_item)
      assert Repo.reload!(media_item)
    end

    test "keeps paths and tasks when a media file cannot be deleted" do
      item = media_item_with_attachments()
      task = task_fixture(%{media_item_id: item.id})
      File.rm!(item.media_filepath)
      File.mkdir!(item.media_filepath)
      File.write!(Path.join(item.media_filepath, "keep"), "not a removable media file")

      assert {:error, {:file_delete_failed, path, reason}} = Media.delete_media_files(item, %{culled_at: now()})
      assert path == item.media_filepath
      assert reason in [:eisdir, :eperm]
      assert Repo.reload!(item).media_filepath == item.media_filepath
      assert Repo.reload!(item).culled_at == nil
      assert Repo.reload!(task).id == task.id
    end

    test "deletes attached tasks" do
      media_item = media_item_fixture()
      task = task_fixture(%{media_item_id: media_item.id})

      assert {:ok, %MediaItem{}} = Media.delete_media_files(media_item)
      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(task) end
    end

    test "deletes the media_item's files" do
      media_item = media_item_with_attachments()

      assert File.exists?(media_item.media_filepath)
      assert {:ok, _} = Media.delete_media_files(media_item)
      refute File.exists?(media_item.media_filepath)
    end

    test "does not delete the media item's metadata files" do
      stub(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""} end)
      media_item = Repo.preload(media_item_with_attachments(), [:metadata, :source])

      update_attrs = %{
        metadata: %{
          metadata_filepath: MetadataFileHelpers.compress_and_store_metadata_for(media_item, %{}),
          thumbnail_filepath: MetadataFileHelpers.download_and_store_thumbnail_for(media_item)
        }
      }

      {:ok, updated_media_item} = Media.update_media_item(media_item, update_attrs)
      metadata = Repo.preload(updated_media_item, :metadata).metadata

      assert {:ok, _} = Media.delete_media_files(updated_media_item)
      assert Repo.reload(metadata)
      assert File.exists?(updated_media_item.metadata.metadata_filepath)

      # cleanup
      Media.delete_media_item(updated_media_item, delete_files: true)
    end

    test "can take additional attributes update media item" do
      media_item = media_item_with_attachments()

      assert {:ok, updated_media_item} = Media.delete_media_files(media_item, %{prevent_download: true})
      assert updated_media_item.prevent_download
      assert updated_media_item.download_prevented_reason == :manual
    end

    test "calls the user script runner" do
      media_item = media_item_with_attachments()

      expect(UserScriptRunnerMock, :run, fn :media_deleted, data ->
        assert data.id == media_item.id

        {:ok, "", 0}
      end)

      assert {:ok, _} = Media.delete_media_files(media_item)
    end
  end

  describe "change_media_item/1" do
    test "change_media_item/1 returns a media_item changeset" do
      media_item = media_item_fixture()
      assert %Ecto.Changeset{} = Media.change_media_item(media_item)
    end

    test "validates the title doesn't start with 'youtube video #'" do
      # This is to account for youtube restricting indexing. See issue #549 for more
      media_item = media_item_fixture()

      assert %Ecto.Changeset{valid?: false} = Media.change_media_item(media_item, %{title: "youtube video #123"})
      assert %Ecto.Changeset{valid?: true} = Media.change_media_item(media_item, %{title: "any other title"})
    end
  end

  describe "change_media_item/1 when testing upload_date_index and source is a channel" do
    test "upload_date_index is set to 99 if it's the only video uploaded that day" do
      source = source_fixture(%{collection_type: :channel})
      media_item = media_item_fixture(%{source_id: source.id, uploaded_at: now()})

      assert media_item.upload_date_index == 99
    end

    test "upload_date_index is set to 98 if it's the second video uploaded that day" do
      source = source_fixture(%{collection_type: :channel})

      media_item_one = media_item_fixture(%{source_id: source.id, uploaded_at: now()})
      media_item_two = media_item_fixture(%{source_id: source.id, uploaded_at: now()})

      assert media_item_one.upload_date_index == 99
      assert media_item_two.upload_date_index == 98
    end

    test "upload_date_index doesn't decrement if the video is uploaded on a different day" do
      source = source_fixture(%{collection_type: :channel})

      media_item_new = media_item_fixture(%{source_id: source.id, uploaded_at: now()})
      media_item_old = media_item_fixture(%{source_id: source.id, uploaded_at: now_minus(1, :day)})

      assert media_item_new.upload_date_index == 99
      assert media_item_old.upload_date_index == 99
    end

    test "recomputes upload_date_index if an upload_date is changed...somehow" do
      source = source_fixture(%{collection_type: :channel})

      media_item_new = media_item_fixture(%{source_id: source.id, uploaded_at: now()})
      media_item_old = media_item_fixture(%{source_id: source.id, uploaded_at: now_minus(1, :day)})

      {:ok, updated_media_item} = Media.update_media_item(media_item_old, %{uploaded_at: now()})

      assert media_item_new.upload_date_index == 99
      assert updated_media_item.upload_date_index == 98
    end

    test "upload_date_index doesn't decrement if the video is for a different source" do
      source_one = source_fixture(%{collection_type: :channel})
      source_two = source_fixture(%{collection_type: :channel})

      media_item_one = media_item_fixture(%{source_id: source_one.id, uploaded_at: now()})
      media_item_two = media_item_fixture(%{source_id: source_two.id, uploaded_at: now()})

      assert media_item_one.upload_date_index == 99
      assert media_item_two.upload_date_index == 99
    end

    test "upload_date_index doesn't decrement if the a video's upload_date is updated but doesn't change" do
      source = source_fixture(%{collection_type: :channel})

      media_item_one = media_item_fixture(%{source_id: source.id, uploaded_at: now()})
      _media_item_two = media_item_fixture(%{source_id: source.id, uploaded_at: now()})

      {:ok, updated_media_item} = Media.update_media_item(media_item_one, %{uploaded_at: now(), title: "New title"})

      assert updated_media_item.upload_date_index == 99
    end

    test "upload_date_index doesn't increment if the a video's upload_date is changed to the same day" do
      source = source_fixture(%{collection_type: :channel})

      media_item_one = media_item_fixture(%{source_id: source.id, uploaded_at: now()})
      _media_item_two = media_item_fixture(%{source_id: source.id, uploaded_at: now()})

      {:ok, updated_media_item} =
        Media.update_media_item(media_item_one, %{uploaded_at: now_plus(1, :minute), title: "New title"})

      assert updated_media_item.upload_date_index == 99
    end
  end

  describe "change_media_item/1 when testing upload_date_index and source is a playlist" do
    test "upload_date_index is set to 0 if it's the only video uploaded that day" do
      source = source_fixture(%{collection_type: :playlist})
      media_item = media_item_fixture(%{source_id: source.id, uploaded_at: now()})

      assert media_item.upload_date_index == 0
    end

    test "upload_date_index is set to 1 if it's the second video uploaded that day" do
      source = source_fixture(%{collection_type: :playlist})

      media_item_one = media_item_fixture(%{source_id: source.id, uploaded_at: now()})
      media_item_two = media_item_fixture(%{source_id: source.id, uploaded_at: now()})

      assert media_item_one.upload_date_index == 0
      assert media_item_two.upload_date_index == 1
    end

    test "upload_date_index doesn't increment if the video is uploaded on a different day" do
      source = source_fixture(%{collection_type: :playlist})

      media_item_new = media_item_fixture(%{source_id: source.id, uploaded_at: now()})
      media_item_old = media_item_fixture(%{source_id: source.id, uploaded_at: now_minus(1, :day)})

      assert media_item_new.upload_date_index == 0
      assert media_item_old.upload_date_index == 0
    end

    test "recomputes upload_date_index if an upload_date is changed...somehow" do
      source = source_fixture(%{collection_type: :playlist})

      media_item_new = media_item_fixture(%{source_id: source.id, uploaded_at: now()})
      media_item_old = media_item_fixture(%{source_id: source.id, uploaded_at: now_minus(1, :day)})

      {:ok, updated_media_item} = Media.update_media_item(media_item_old, %{uploaded_at: now()})

      assert media_item_new.upload_date_index == 0
      assert updated_media_item.upload_date_index == 1
    end

    test "upload_date_index doesn't increment if the video is for a different source" do
      source_one = source_fixture(%{collection_type: :playlist})
      source_two = source_fixture(%{collection_type: :playlist})

      media_item_one = media_item_fixture(%{source_id: source_one.id, uploaded_at: now()})
      media_item_two = media_item_fixture(%{source_id: source_two.id, uploaded_at: now()})

      assert media_item_one.upload_date_index == 0
      assert media_item_two.upload_date_index == 0
    end

    test "upload_date_index doesn't increment if the a video's upload_date is updated but doesn't change" do
      source = source_fixture(%{collection_type: :playlist})

      media_item_one = media_item_fixture(%{source_id: source.id, uploaded_at: now()})
      _media_item_two = media_item_fixture(%{source_id: source.id, uploaded_at: now()})

      {:ok, updated_media_item} = Media.update_media_item(media_item_one, %{uploaded_at: now(), title: "New title"})

      assert updated_media_item.upload_date_index == 0
    end

    test "upload_date_index doesn't increment if the a video's upload_date is changed to the same day" do
      source = source_fixture(%{collection_type: :playlist})

      media_item_one = media_item_fixture(%{source_id: source.id, uploaded_at: now()})
      _media_item_two = media_item_fixture(%{source_id: source.id, uploaded_at: now()})

      {:ok, updated_media_item} =
        Media.update_media_item(media_item_one, %{uploaded_at: now_plus(1, :minute), title: "New title"})

      assert updated_media_item.upload_date_index == 0
    end
  end
end
