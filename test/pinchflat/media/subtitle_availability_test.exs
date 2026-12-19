defmodule Pinchflat.Media.SubtitleAvailabilityTest do
  use Pinchflat.DataCase, async: false

  import Mox
  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Media.SubtitleAvailability
  alias Pinchflat.Reconciliation.PlanBuilder
  alias Pinchflat.Reconciliation.ReconcilePlan
  alias Pinchflat.Reconciliation.ReconcilePlanItem
  alias Pinchflat.Repo

  setup :verify_on_exit!

  describe "preferences_fingerprint/1" do
    test "changes when subtitle preferences change" do
      base = media_profile_fixture(%{download_subs: true, download_auto_subs: false, sub_langs: "en"})
      auto = media_profile_fixture(%{download_subs: true, download_auto_subs: true, sub_langs: "en"})
      french = media_profile_fixture(%{download_subs: true, download_auto_subs: false, sub_langs: "fr"})

      assert SubtitleAvailability.preferences_fingerprint(base) !=
               SubtitleAvailability.preferences_fingerprint(auto)

      assert SubtitleAvailability.preferences_fingerprint(base) !=
               SubtitleAvailability.preferences_fingerprint(french)
    end
  end

  describe "confirmed_unavailable?/3" do
    test "returns true within recheck interval for matching preferences" do
      profile = media_profile_fixture(%{download_subs: true, download_auto_subs: false, sub_langs: "en"})
      source = source_fixture(%{media_profile_id: profile.id})
      item = media_item_fixture(%{source_id: source.id, subtitle_filepaths: []})

      {:ok, item} = SubtitleAvailability.record_check_result(item, profile, :none_matching)
      assert SubtitleAvailability.confirmed_unavailable?(item, profile)

      # After recheck interval expires, item should be eligible again
      future = DateTime.add(DateTime.utc_now(), SubtitleAvailability.recheck_interval_days() + 1, :day)
      refute SubtitleAvailability.confirmed_unavailable?(item, profile, future)

      # When preferences change, item should be eligible again
      changed_profile = %{profile | download_auto_subs: true}
      refute SubtitleAvailability.confirmed_unavailable?(item, changed_profile)
    end

    test "does not treat :unknown as confirmed unavailable" do
      profile = media_profile_fixture(%{download_subs: true, sub_langs: "en"})
      source = source_fixture(%{media_profile_id: profile.id})
      item = media_item_fixture(%{source_id: source.id, subtitle_filepaths: []})

      {:ok, item} = SubtitleAvailability.record_check_result(item, profile, :unknown)
      refute SubtitleAvailability.confirmed_unavailable?(item, profile)
    end
  end

  describe "PlanBuilder subtitle skipping" do
    test "skips disabled, archived, unavailable, and confirmed-unavailable items" do
      profile = media_profile_fixture(%{download_subs: true, download_auto_subs: false, sub_langs: "en"})
      active_source = source_fixture(%{media_profile_id: profile.id})

      archived_source =
        source_fixture(%{media_profile_id: profile.id})
        |> Ecto.Changeset.change(archived_at: DateTime.utc_now() |> DateTime.truncate(:second))
        |> Repo.update!()

      media_path = Path.join(System.tmp_dir!(), "sub_avail_#{System.unique_integer([:positive])}.mp4")
      File.write!(media_path, "video")
      on_exit(fn -> File.rm(media_path) end)

      stub(YtDlpRunnerMock, :run, fn _url, _action, _opts, _ot, _addl ->
        {:ok, ~s({"filename":"#{media_path}"})}
      end)

      disabled_item =
        media_item_fixture(%{
          source_id: active_source.id,
          media_downloaded_at: DateTime.utc_now() |> DateTime.truncate(:second),
          media_filepath: media_path,
          subtitle_filepaths: [],
          disable_subtitle_fetching: true
        })

      unavailable_item =
        media_item_fixture(%{
          source_id: active_source.id,
          media_downloaded_at: DateTime.utc_now() |> DateTime.truncate(:second),
          media_filepath: media_path,
          subtitle_filepaths: [],
          unavailable_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      none_matching_item =
        media_item_fixture(%{
          source_id: active_source.id,
          media_downloaded_at: DateTime.utc_now() |> DateTime.truncate(:second),
          media_filepath: media_path,
          subtitle_filepaths: []
        })

      {:ok, none_matching_item} =
        SubtitleAvailability.record_check_result(none_matching_item, profile, :none_matching)

      archived_item =
        media_item_fixture(%{
          source_id: archived_source.id,
          media_downloaded_at: DateTime.utc_now() |> DateTime.truncate(:second),
          media_filepath: media_path,
          subtitle_filepaths: []
        })

      {:ok, plan} =
        %ReconcilePlan{}
        |> ReconcilePlan.changeset(%{
          scope: :all,
          mode: :online,
          state: :building
        })
        |> Repo.insert()

      assert {:ok, _plan} = PlanBuilder.build_plan_items(plan)
      rows = Repo.all(from i in ReconcilePlanItem, where: i.reconcile_plan_id == ^plan.id)

      sub_row_for = fn id ->
        Enum.find(rows, fn r -> r.media_item_id == id and r.attribute == "subtitles" end)
      end

      assert %{action: :skip, detail: "Subtitle fetching is disabled for this video"} =
               sub_row_for.(disabled_item.id)

      assert %{action: :skip, detail: "Video is permanently unavailable; skipping remote subtitle backfill"} =
               sub_row_for.(unavailable_item.id)

      refute match?(%{action: :backfill}, sub_row_for.(archived_item.id))

      assert %{action: :skip, detail: detail} = sub_row_for.(none_matching_item.id)
      assert detail =~ "No matching manual en subtitles were found"
    end
  end
end
