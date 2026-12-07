defmodule PinchflatWeb.Sources.SourceHTMLTest do
  use Pinchflat.DataCase

  import Phoenix.LiveViewTest
  import Pinchflat.SourcesFixtures

  alias PinchflatWeb.CustomComponents.TextComponents
  alias PinchflatWeb.Sources.SourceHTML

  describe "cutoff_date_presets/1" do
    test "subtracts calendar days across the spring DST change" do
      now = DateTime.from_naive!(~N[2026-03-10 00:30:00], "America/New_York")

      assert SourceHTML.cutoff_date_presets(now) == [
               {"7 days", "2026-03-03"},
               {"14 days", "2026-02-24"},
               {"30 days", "2026-02-08"},
               {"60 days", "2026-01-09"},
               {"90 days", "2025-12-10"},
               {"180 days", "2025-09-11"},
               {"365 days", "2025-03-10"}
             ]
    end

    test "subtracts calendar days across the autumn DST change" do
      now = DateTime.from_naive!(~N[2026-11-03 23:30:00], "America/New_York")

      assert {"7 days", "2026-10-27"} in SourceHTML.cutoff_date_presets(now)
    end

    test "keeps the local date when it differs from UTC" do
      now = DateTime.from_naive!(~N[2026-03-10 00:30:00], "Asia/Tokyo")

      assert {"7 days", "2026-03-03"} in SourceHTML.cutoff_date_presets(now)
    end
  end

  # `next_check_at/1` only reads each task's job worker and scheduled_at, so a
  # bare map stands in for the loaded task
  defp task(worker, scheduled_at) do
    %{job: %{worker: worker, scheduled_at: scheduled_at}}
  end

  defp in_hours(hours), do: DateTime.add(DateTime.utc_now(), hours, :hour)

  describe "next_check_at/1" do
    test "returns the soonest scheduled indexing run" do
      soon = in_hours(1)

      tasks = [
        task("Pinchflat.SlowIndexing.MediaCollectionIndexingWorker", in_hours(6)),
        task("Pinchflat.FastIndexing.FastIndexingWorker", soon)
      ]

      assert SourceHTML.next_check_at(tasks) == soon
    end

    test "ignores tasks that aren't indexing runs" do
      later = in_hours(6)

      tasks = [
        task("Pinchflat.Downloading.MediaDownloadWorker", in_hours(1)),
        task("Pinchflat.SlowIndexing.MediaCollectionIndexingWorker", later)
      ]

      assert SourceHTML.next_check_at(tasks) == later
    end

    test "returns nil when nothing is scheduled" do
      assert SourceHTML.next_check_at([]) == nil
      assert SourceHTML.next_check_at([task("Pinchflat.Downloading.MediaDownloadWorker", in_hours(1))]) == nil
    end

    test "returns nil when an indexing task has no scheduled_at" do
      assert SourceHTML.next_check_at([task("Pinchflat.FastIndexing.FastIndexingWorker", nil)]) == nil
    end

    # An executing job's scheduled_at is by definition in the past, and an overdue
    # available one can be too - neither should render as "Next check: 2 hours ago"
    test "returns :now when the soonest run is already due" do
      tasks = [
        task("Pinchflat.SlowIndexing.MediaCollectionIndexingWorker", in_hours(-2)),
        task("Pinchflat.FastIndexing.FastIndexingWorker", in_hours(1))
      ]

      assert SourceHTML.next_check_at(tasks) == :now
    end
  end

  describe "source_url_label/1" do
    test "collapses a channel URL to its handle" do
      assert SourceHTML.source_url_label("https://www.youtube.com/@some-fake-channel") == "@some-fake-channel"
      assert SourceHTML.source_url_label("https://www.youtube.com/@some-fake-channel/videos") == "@some-fake-channel"
    end

    test "uses a readable label for a playlist URL" do
      assert SourceHTML.source_url_label("https://www.youtube.com/playlist?list=PLxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx") ==
               "Open playlist on YouTube"
    end

    test "prefers the playlist label when a playlist lives under a channel URL" do
      assert SourceHTML.source_url_label(
               "https://www.youtube.com/@some-fake-channel/videos?list=PLxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
             ) ==
               "Open playlist on YouTube"
    end

    test "strips the scheme, www, and trailing slash from anything else" do
      assert SourceHTML.source_url_label("https://www.youtube.com/c/SomeChannel/") == "youtube.com/c/SomeChannel"
    end

    test "returns nil when there is no URL" do
      assert SourceHTML.source_url_label(nil) == nil
    end
  end

  describe "collection_type_label/1" do
    test "names each collection type" do
      assert SourceHTML.collection_type_label(:channel) == "Channel"
      assert SourceHTML.collection_type_label(:playlist) == "Playlist"
      assert SourceHTML.collection_type_label(:video) == "Video"
    end

    test "returns nil for a source with no recorded type" do
      assert SourceHTML.collection_type_label(nil) == nil
    end
  end

  describe "collection_type_icon/1" do
    test "uses a play icon for single-video sources" do
      assert SourceHTML.collection_type_icon(:video) == "hero-play-circle"
    end
  end

  describe "info_groups/1" do
    test "zero retention does not promise that files are kept forever" do
      source = Repo.preload(source_fixture(retention_period_days: 0), :media_profile)
      storage = Enum.find(SourceHTML.info_groups(source), &(&1.title == "Storage"))
      retention = Enum.find(storage.fields, &(&1.label == "Retention period"))

      assert retention.value == "No age-based cleanup (source override)"
      assert retention.help =~ "Cutoff cleanup can delete files sooner"
    end

    test "shows inherited effective retention in source details" do
      profile = Pinchflat.ProfilesFixtures.media_profile_fixture(%{retention_period_days: 5})
      source = Repo.preload(source_fixture(media_profile_id: profile.id), :media_profile)
      storage = Enum.find(SourceHTML.info_groups(source), &(&1.title == "Storage"))
      retention = Enum.find(storage.fields, &(&1.label == "Retention period"))

      assert retention.value == "5 days (profile default)"
      assert retention.help =~ "Changing the profile"
    end

    test "shows the effective storage policy even without a source override" do
      source = Repo.preload(source_fixture(), :media_profile)
      flags = Map.new(SourceHTML.info_groups(source), &{&1.title, &1.any_set?})

      assert flags["Identity"]
      assert flags["Indexing"]
      refute flags["Filters"]
      assert flags["Storage"]
    end

    test "labels selected playlists according to playlist_filter_mode" do
      include_source =
        source_fixture(%{playlist_filter_mode: :include, excluded_playlist_ids: ["PLone"]})
        |> Repo.preload(:media_profile)

      exclude_source =
        source_fixture(%{playlist_filter_mode: :exclude, excluded_playlist_ids: ["PLtwo"]})
        |> Repo.preload(:media_profile)

      include_filters = Enum.find(SourceHTML.info_groups(include_source), &(&1.title == "Filters"))
      exclude_filters = Enum.find(SourceHTML.info_groups(exclude_source), &(&1.title == "Filters"))

      assert Enum.find(include_filters.fields, &(&1.label == "Only these playlists")).value == "PLone"
      assert Enum.find(exclude_filters.fields, &(&1.label == "Excluded playlists")).value == "PLtwo"
    end
  end

  describe "time_until_label/2" do
    test "rounds to a single unit" do
      now = ~U[2026-12-05 12:00:00Z]

      assert SourceHTML.time_until_label(DateTime.add(now, 1, :second), now) == "1 sec"
      assert SourceHTML.time_until_label(DateTime.add(now, 45, :second), now) == "45 secs"
      assert SourceHTML.time_until_label(DateTime.add(now, 90, :second), now) == "2 mins"
      assert SourceHTML.time_until_label(DateTime.add(now, 100, :minute), now) == "2 hrs"
      assert SourceHTML.time_until_label(DateTime.add(now, 59 * 60 + 40, :second), now) == "1 hr"
      assert SourceHTML.time_until_label(DateTime.add(now, 23 * 60 + 50, :minute), now) == "1 day"
      assert SourceHTML.time_until_label(DateTime.add(now, 3, :day), now) == "3 days"
    end

    test "reads 0 secs once the time has passed, and nil for anything but a datetime" do
      now = ~U[2026-12-05 12:00:00Z]

      assert SourceHTML.time_until_label(DateTime.add(now, -5, :second), now) == "0 secs"
      assert SourceHTML.time_until_label(:now, now) == nil
    end
  end

  describe "description_lines/1" do
    test "splits on line breaks, not on length" do
      long_line = String.duplicate("word ", 200)

      assert SourceHTML.description_lines(long_line) == [String.trim(long_line)]
      assert SourceHTML.description_lines("one\r\ntwo\n\nfour\n") == ["one", "two", "", "four"]
    end

    test "is empty without a description" do
      assert SourceHTML.description_lines(nil) == []
      assert SourceHTML.description_lines("  \n ") == []
    end
  end

  describe "source_library_header/1" do
    defp render_header(source, pending_tasks \\ []) do
      render_component(&SourceHTML.source_library_header/1,
        source: source,
        status: :ok,
        pending_tasks: pending_tasks
      )
    end

    defp indexing_task(scheduled_at) do
      %{job: %{worker: "Pinchflat.FastIndexing.FastIndexingWorker", scheduled_at: scheduled_at}}
    end

    test "collapses a description of more than three lines behind Show more" do
      source = source_fixture(%{description: "one\ntwo\nthree\nfour\nfive"})

      html = render_header(source)

      assert html =~ ~r/<p class="whitespace-pre-line text-left">one\ntwo\nthree<\/p>/
      assert html =~ ~r/class="theme-fade-line"[^>]*>four<\/p>/
      assert html =~ ~r/id="source-description-more"[^>]*>four\nfive<\/p>/
      assert html =~ ~s(aria-controls="source-description-more")
      assert html =~ "Show more"
    end

    test "shows a description of three lines or fewer in full, however long they are" do
      source = source_fixture(%{description: "one\ntwo\n" <> String.duplicate("long ", 300)})

      html = render_header(source)

      refute html =~ "Show more"
      refute html =~ "theme-fade-line"
    end

    test "counts down to the next check with its date and time in the tooltip" do
      next_check = DateTime.add(DateTime.utc_now(), 100, :minute)

      html = render_header(source_fixture(), [indexing_task(next_check)])
      [_, countdown] = String.split(html, ~s(id="source-next-check"), parts: 2)

      assert countdown =~
               ~r/Next check in<\/span><span class="sm:hidden">In<\/span>\s*<span x-text="label">2 hrs<\/span>/

      assert countdown =~ "Next check: #{TextComponents.format_datetime_in_zone(next_check, "%Y-%m-%d %H:%M")}"
      assert countdown =~ ~s[countdown(&quot;#{DateTime.to_iso8601(next_check)}&quot;)]
    end

    test "says Checking now when the next check is already due" do
      html = render_header(source_fixture(), [indexing_task(DateTime.utc_now())])

      assert html =~ ~r/<span x-show="due">Checking now<\/span>/
      refute html =~ "Next check: "
    end

    test "leaves out the countdown when nothing is scheduled" do
      refute render_header(source_fixture()) =~ "source-next-check"
    end
  end

  describe "source_statistics/1" do
    test "pads every block alike in the two-column phone grid, with borders only between blocks" do
      statistics = %{downloaded: 12, pending: 0, failed: 0, prevented: 2, unavailable: 0}

      classes =
        render_component(&SourceHTML.source_statistics/1, statistics: statistics)
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("dl > div")
        |> Enum.map(&(&1 |> LazyHTML.attribute("class") |> hd() |> String.split()))

      assert length(classes) == 5
      assert Enum.all?(classes, &("px-3" in &1 and "first:pl-0" not in &1 and "last:pr-0" not in &1))

      [downloaded, pending, failed, prevented, skipped] = classes
      refute "border-l" in downloaded or "border-t" in downloaded
      assert "border-l" in pending and "border-t" not in pending
      assert "border-t" in failed and "border-l" not in failed
      assert "border-t" in prevented and "border-l" in prevented
      assert "border-t" in skipped and "border-l" not in skipped
      assert Enum.all?([pending, failed, prevented, skipped], &("sm:border-l" in &1))
    end
  end
end
