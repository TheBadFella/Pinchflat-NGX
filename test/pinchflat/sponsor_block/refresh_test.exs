defmodule Pinchflat.SponsorBlock.RefreshTest do
  use ExUnit.Case, async: true

  import Mox

  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Profiles.MediaProfile
  alias Pinchflat.Sources.Source
  alias Pinchflat.SponsorBlock.Refresh
  alias Pinchflat.SponsorBlock.Remux

  setup :verify_on_exit!

  @tag :tmp_dir
  test "keeps the verified native timeline across refreshes and skips an unchanged remux", %{tmp_dir: dir} do
    path = Path.join(dir, "original.mp4")

    {_, 0} =
      System.cmd("ffmpeg", [
        "-v",
        "error",
        "-f",
        "lavfi",
        "-i",
        "testsrc2=duration=3:size=160x90:rate=10",
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=1000:duration=3",
        "-c:v",
        "libx264",
        "-c:a",
        "aac",
        path
      ])

    original = File.read!(path)

    item = %MediaItem{
      media_id: "CcTxty0yc6Q",
      duration_seconds: 3,
      title: "Fixture",
      media_filepath: path,
      source: %Source{
        collection_type: :channel,
        media_profile: %MediaProfile{sponsorblock_mark_categories: ["sponsor"]}
      }
    }

    expect(HTTPClientMock, :get_with_response, 2, fn _, [], _ ->
      {:ok,
       %{
         status: 200,
         body:
           Jason.encode!([
             %{"segment" => [1, 2], "category" => "sponsor", "actionType" => "skip", "videoDuration" => 3}
           ])
       }}
    end)

    assert {:ok, staged} = Refresh.stage(item)

    assert {:ok,
            %{
              native_chapters: [],
              chapters: [
                {0, 1000, "Fixture"},
                {1000, 2000, "[SponsorBlock]: Sponsor"},
                {2000, 3000, "Fixture"}
              ]
            }} = Remux.inspect_media(staged)

    assert {:ok, :unchanged} = Refresh.stage(%{item | media_filepath: staged})
    assert File.read!(path) == original
  end
end
