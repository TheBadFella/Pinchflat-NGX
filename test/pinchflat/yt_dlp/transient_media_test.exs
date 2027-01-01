defmodule Pinchflat.YtDlp.TransientMediaTest do
  use ExUnit.Case, async: true

  alias Pinchflat.YtDlp.TransientMedia

  describe "upcoming_delay/1" do
    test "waits for YouTube Premieres using the live countdown limits" do
      assert TransientMedia.upcoming_delay("ERROR: [youtube] abc: Premieres in 10 minutes\n") == 2400
      assert TransientMedia.upcoming_delay("Premieres in 1 hour.") == 5400
      assert TransientMedia.upcoming_delay("Premieres in a few moments.") == 1800
      assert TransientMedia.upcoming_delay("ERROR: [youtube] abc: Premiere will begin shortly\n") == 1800
      assert TransientMedia.upcoming_delay("Premieres in 2 days") == 86_400
    end

    test "a final access error takes precedence over an earlier countdown" do
      refute TransientMedia.upcoming_delay("Premieres in 10 minutes\nERROR: Private video")
      refute TransientMedia.upcoming_delay("Premieres in -1 hour")
    end
  end

  describe "error?/1" do
    test "recognizes upcoming live events" do
      assert TransientMedia.error?("ERROR: [youtube] abc: This live event will begin in a few moments.\n")
    end

    test "recognizes offline live events" do
      assert TransientMedia.error?("ERROR: [youtube] abc: Offline.\n")
    end

    test "ignores other errors" do
      refute TransientMedia.error?("ERROR: [youtube] abc: Video unavailable")
    end
  end

  describe "matched_reason/1" do
    test "returns the matched phrase" do
      assert TransientMedia.matched_reason("ERROR: [youtube] abc: Offline.") == "Offline."
    end
  end
end
