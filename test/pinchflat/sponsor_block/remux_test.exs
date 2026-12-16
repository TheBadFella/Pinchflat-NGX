defmodule Pinchflat.SponsorBlock.RemuxTest do
  use ExUnit.Case, async: true

  alias Pinchflat.SponsorBlock.Remux

  @chapters [{0, 1000, "Intro #1"}, {1000, 2000, "[SponsorBlock]: Sponsor"}, {2000, 3000, "Main"}]

  @tag :tmp_dir
  test "stages an MP4 with new chapters and keeps the audio and video packets", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "fixture.mp4")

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

    old_file = File.read!(path)

    assert {:ok, %{chapters: []}} = Remux.inspect_media(path)
    assert {:ok, staged} = Remux.stage(path, @chapters)
    assert {:ok, %{chapters: @chapters}} = Remux.inspect_media(staged)
    assert File.read!(path) == old_file
    native = [{0, 3000, "Main"}]
    assert {:ok, remark} = Remux.stage(staged, native, native)
    assert {:ok, %{chapters: ^native, native_chapters: ^native}} = Remux.inspect_media(remark)
  end

  @tag :tmp_dir
  test "stages a Matroska file and keeps its native chapter baseline", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "fixture.mkv")

    {_, 0} =
      System.cmd("ffmpeg", [
        "-v",
        "error",
        "-f",
        "lavfi",
        "-i",
        "testsrc2=duration=3:size=160x90:rate=10",
        "-c:v",
        "libx264",
        path
      ])

    original = File.read!(path)

    assert {:ok, staged} = Remux.stage(path, @chapters, [])
    assert {:ok, %{chapters: @chapters, native_chapters: []}} = Remux.inspect_media(staged)
    assert File.read!(path) == original
  end
end
