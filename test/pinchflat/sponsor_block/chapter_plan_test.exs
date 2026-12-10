defmodule Pinchflat.SponsorBlock.ChapterPlanTest do
  use ExUnit.Case, async: true

  alias Pinchflat.SponsorBlock.ChapterPlan

  @native [{0, 3000, "Opening"}, {3000, 9000, "Main"}]

  test "preserves native titles around a changed mark, including a native boundary" do
    previous = [{0, 3000, "Opening"}, {3000, 6000, "Main"}, {6000, 9000, "[SponsorBlock]: Sponsor"}]
    marks = [{2000, 4000, "sponsor"}]
    expected = [{0, 2000, "Opening"}, {2000, 4000, "[SponsorBlock]: Sponsor"}, {4000, 9000, "Main"}]

    assert {:replace, ^expected} = ChapterPlan.compare(@native, previous, marks, 9000, "Untitled")
    assert :unchanged = ChapterPlan.compare(@native, expected, marks, 9000, "Untitled")
  end

  test "a removed last mark restores the unmodified native timeline" do
    old = [{0, 9000, "[SponsorBlock]: Sponsor"}]
    assert {:replace, @native} = ChapterPlan.compare(@native, old, [], 9000, "Untitled")
    assert :unchanged = ChapterPlan.compare(@native, @native, [], 9000, "Untitled")
    assert {:replace, []} = ChapterPlan.compare([], old, [], 9000, "Untitled")
  end
end
