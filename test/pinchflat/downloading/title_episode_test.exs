defmodule Pinchflat.Downloading.TitleEpisodeTest do
  use ExUnit.Case, async: true

  alias Pinchflat.Downloading.TitleEpisode

  describe "parse/2 with default pattern" do
    test "extracts episode numbers from common episode markers" do
      assert {:ok, 2301} = TitleEpisode.parse("My Show - Episode 2301 - Full Episode")
      assert {:ok, 2301} = TitleEpisode.parse("Ep 2301")
      assert {:ok, 2301} = TitleEpisode.parse("Ep. 2301")
      assert {:ok, 42} = TitleEpisode.parse("EP: 42")
      assert {:ok, 42} = TitleEpisode.parse("Episode - 42")
      assert {:ok, 2301} = TitleEpisode.parse("Episode No. 2301")
      assert {:ok, 7} = TitleEpisode.parse("episode_7")
      assert {:ok, 42} = TitleEpisode.parse("Episode 0042")
      assert {:ok, 0} = TitleEpisode.parse("Episode 0")
    end

    test "takes the first number when multiple episodes appear" do
      assert {:ok, 2301} = TitleEpisode.parse("Ep 2301 & 2302")
      assert {:ok, 2301} = TitleEpisode.parse("Ep 2301-2302")
    end

    test "does not match partial words or unmatched titles" do
      assert :error = TitleEpisode.parse("Epic 2")
      assert :error = TitleEpisode.parse("Deep 5")
      assert :error = TitleEpisode.parse("Repeat 3")
      assert :error = TitleEpisode.parse("Step 4")
      assert :error = TitleEpisode.parse("Promo - Coming soon")
      assert :error = TitleEpisode.parse("")
      assert :error = TitleEpisode.parse(nil)
    end
  end

  describe "parse/2 with custom pattern" do
    test "extracts from first capture group" do
      assert {:ok, 7} = TitleEpisode.parse("Part 7", ~S"Part\s+(\d+)")
    end

    test "prefers named episode capture group when present" do
      assert {:ok, 42} = TitleEpisode.parse("S02 Episode 42", ~S"S(\d+)\s+Episode\s+(?<episode>\d+)")
    end

    test "falls back to whole match when pattern has no capture group" do
      assert {:ok, 99} = TitleEpisode.parse("Item #99", ~S"#\d+")
    end

    test "returns :error for invalid pattern or non-matching title" do
      assert :error = TitleEpisode.parse("Part 7", "[")
      assert :error = TitleEpisode.parse("Promo", ~S"Part\s+(\d+)")
      assert :error = TitleEpisode.parse("Part ABC", ~S"Part\s+(\w+)")
    end
  end

  describe "season_for/2" do
    test "maps episodes into 100-episode blocks by default" do
      assert 0 = TitleEpisode.season_for(0)
      assert 0 = TitleEpisode.season_for(1)
      assert 0 = TitleEpisode.season_for(100)
      assert 100 = TitleEpisode.season_for(101)
      assert 2300 = TitleEpisode.season_for(2301)
      assert 2300 = TitleEpisode.season_for(2400)
      assert 2400 = TitleEpisode.season_for(2401)
    end

    test "supports custom block sizes and nil (default 100)" do
      assert 2300 = TitleEpisode.season_for(2301, nil)
      assert 2300 = TitleEpisode.season_for(2301, 50)
      assert 2000 = TitleEpisode.season_for(2301, 1000)
      assert 0 = TitleEpisode.season_for(0, 50)
    end
  end
end
