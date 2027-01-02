defmodule Pinchflat.Downloading.QualityComparisonTest do
  use ExUnit.Case, async: true

  alias Pinchflat.Downloading.QualityComparison

  @prefs [video_preferences: ["av01", "vp9"], audio_preferences: ["opus", "m4a"]]

  @cases [
    {"a taller picture", [height: 1080], [height: 720], [], :upgrade},
    {"a shorter picture despite a higher bit rate", [height: 720, bit_rate: "9000000"], [height: 1080], [], :downgrade},
    {"portrait and landscape of the same size", [width: 1080, height: 1920], [width: 1920, height: 1080], [], :same},
    {"a higher frame rate", [fps: "60/1"], [fps: "30/1"], [], :upgrade},
    {"a frame rate difference under 1 fps", [fps: "30000/1001"], [fps: "30/1"], [], :same},
    {"lost HDR when preferred", [transfer: "bt709"], [transfer: "smpte2084"], [prefer_hdr: true], :downgrade},
    {"gained HDR when preferred", [transfer: "arib-std-b67"], [transfer: "bt709"], [prefer_hdr: true], :upgrade},
    {"lost HDR when not preferred", [transfer: "bt709"], [transfer: "smpte2084"], [], :same},
    {"a preferred video codec", [codec: "av1"], [codec: "h264"], @prefs, :upgrade},
    {"a less preferred video codec", [codec: "h264"], [codec: "vp9"], @prefs, :downgrade},
    {"a codec change without a preference", [codec: "h264", bit_rate: "100"], [codec: "vp9"], [], :same},
    {"better video but worse audio", [codec: "av1", audio: "aac"], [codec: "vp9", audio: "opus"], @prefs, :downgrade},
    {"a lost audio track", [audio: nil], [], [], :downgrade},
    {"a lower bit rate", [bit_rate: "900000"], [bit_rate: "1000000"], [], :downgrade},
    {"a bit rate within 5 percent", [bit_rate: "960000"], [bit_rate: "1000000"], [], :same},
    {"a lower file average when neither has a stream rate", [bit_rate: nil, size: "500"], [bit_rate: nil], [],
     :downgrade},
    {"a file average is not set against a stream rate", [bit_rate: nil, size: "500"], [], [], :same},
    {"a lower bit rate on a shorter file", [bit_rate: "900000", duration: "10.0"],
     [bit_rate: "1000000", duration: "20.0"], [], :same},
    {"a lower bit rate with an unknown length", [bit_rate: "900000", duration: nil], [bit_rate: "1000000"], [], :same}
  ]

  for {name, candidate, current, opts, expected} <- @cases do
    test "#{name} is #{expected}" do
      candidate = probe(unquote(Macro.escape(candidate)))
      current = probe(unquote(Macro.escape(current)))

      assert QualityComparison.compare(candidate, current, unquote(opts)) == unquote(expected)
    end
  end

  test "audio-only files compare their audio" do
    assert QualityComparison.compare(audio("48000"), audio("128000")) == :downgrade
    assert QualityComparison.compare(audio("128000"), audio("48000")) == :upgrade
  end

  test "audio against video is different media" do
    assert QualityComparison.compare(audio("128000"), probe([])) == :different_media
  end

  test "a file without usable streams or dimensions is unknown" do
    empty = %{format: %{}, video: %{}, audio: %{}}

    assert QualityComparison.compare(empty, probe([])) == :unknown
    assert QualityComparison.compare(probe(height: nil), probe([])) == :unknown
  end

  defp probe(overrides) do
    fields =
      Keyword.merge(
        [
          width: 3840,
          height: 1080,
          fps: "30/1",
          codec: "vp9",
          bit_rate: "1000000",
          transfer: "bt709",
          audio: "opus",
          size: "1000",
          duration: "1.0"
        ],
        overrides
      )

    %{
      format: %{"size" => fields[:size], "duration" => fields[:duration]},
      video: %{
        "width" => fields[:width],
        "height" => fields[:height],
        "avg_frame_rate" => fields[:fps],
        "codec_name" => fields[:codec],
        "bit_rate" => fields[:bit_rate],
        "color_transfer" => fields[:transfer]
      },
      audio: if(fields[:audio], do: %{"codec_name" => fields[:audio]}, else: %{})
    }
  end

  defp audio(bit_rate),
    do: %{format: %{"duration" => "1.0"}, video: %{}, audio: %{"codec_name" => "opus", "bit_rate" => bit_rate}}
end
