defmodule Pinchflat.Sources.TitleEpisodeValidationTest do
  use Pinchflat.DataCase

  alias Pinchflat.Sources.Source

  defp base_source do
    %Source{original_url: "https://www.youtube.com/@example", media_profile_id: 1}
  end

  describe "title episode source fields" do
    test "both fields default to nil" do
      cs = Source.changeset(base_source(), %{})
      assert cs.valid?
      assert get_field(cs, :episode_number_regex) == nil
      assert get_field(cs, :episode_season_block_size) == nil
    end

    test "accepts valid episode_number_regex and rejects invalid regex" do
      assert %{valid?: true} = Source.changeset(base_source(), %{episode_number_regex: ~S"Part\s+(\d+)"})

      cs = Source.changeset(base_source(), %{episode_number_regex: "["})
      refute cs.valid?
      assert %{episode_number_regex: ["is not a valid regular expression"]} = errors_on(cs)
    end

    test "treats blank strings as nil for both fields" do
      source = %Source{
        original_url: "https://www.youtube.com/@example",
        media_profile_id: 1,
        episode_number_regex: ~S"Part\s+(\d+)",
        episode_season_block_size: 50
      }

      cs = Source.changeset(source, %{episode_number_regex: "   ", episode_season_block_size: ""})
      assert cs.valid?
      assert get_field(cs, :episode_number_regex) == nil
      assert get_field(cs, :episode_season_block_size) == nil
    end

    test "validates episode_season_block_size bounds (1..100_000)" do
      assert %{valid?: true} = Source.changeset(base_source(), %{episode_season_block_size: 1})
      assert %{valid?: true} = Source.changeset(base_source(), %{episode_season_block_size: 100_000})

      cs_zero = Source.changeset(base_source(), %{episode_season_block_size: 0})
      refute cs_zero.valid?
      assert %{episode_season_block_size: [_]} = errors_on(cs_zero)

      cs_large = Source.changeset(base_source(), %{episode_season_block_size: 100_001})
      refute cs_large.valid?
      assert %{episode_season_block_size: [_]} = errors_on(cs_large)
    end
  end
end
