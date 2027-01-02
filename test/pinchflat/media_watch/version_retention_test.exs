defmodule Pinchflat.MediaWatch.VersionRetentionTest do
  use Pinchflat.DataCase, async: true

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.MediaWatch
  alias Pinchflat.MediaWatch.MediaWatchEvent
  alias Pinchflat.MediaWatch.OriginalArchive
  alias Pinchflat.MediaWatch.VersionComparison
  alias Pinchflat.Repo

  describe "VersionComparison.classify/4" do
    test "classifies audio-only files by codec, channels, duration and bit rate" do
      base = audio_probe()

      assert classify(base, audio_probe(%{"bit_rate" => "130000"})) == :equivalent_streams
      assert classify(base, audio_probe(%{"bit_rate" => "96000"})) == :different
      assert classify(base, audio_probe(%{"codec_name" => "aac"})) == :different
      assert classify(base, audio_probe(%{"channels" => 1})) == :different
      assert classify(base, audio_probe(%{}, %{"duration" => "130.0"})) == :different
    end

    test "uses the file average when neither audio stream has a bit rate" do
      base = audio_probe(%{"bit_rate" => nil})

      assert classify(base, audio_probe(%{"bit_rate" => nil}, %{"size" => "1920500"})) == :equivalent_streams
      assert classify(base, audio_probe(%{"bit_rate" => nil}, %{"size" => "960000"})) == :different
    end

    test "does not treat unknown bit rates as equal" do
      audio = audio_probe(%{"bit_rate" => nil}, %{"size" => nil})
      video = %{audio | video: %{"width" => 320, "height" => 180, "codec_name" => "h264"}}

      assert classify(audio, audio) == :different
      assert classify(video, video) == :different
    end

    test "never treats audio-only and video as equivalent" do
      video = %{audio_probe() | video: %{"width" => 320, "height" => 180, "codec_name" => "h264"}}

      assert classify(audio_probe(), video) == :different
      assert classify(video, audio_probe()) == :different
    end

    test "classifies byte-for-byte identical files as :identical_bytes" do
      dir = Path.join(System.tmp_dir!(), "mw_cmp_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      a = Path.join(dir, "a.mp4")
      b = Path.join(dir, "b.mp4")
      File.write!(a, "same exact bytes")
      File.write!(b, "same exact bytes")

      probe = %{
        format: %{"duration" => "10.0"},
        video: %{
          "width" => 1920,
          "height" => 1080,
          "avg_frame_rate" => "30/1",
          "codec_name" => "vp9",
          "bit_rate" => "1000000"
        },
        audio: %{"codec_name" => "opus", "channels" => 2}
      }

      assert VersionComparison.classify(a, b, probe, probe) == :identical_bytes
    end

    test "classifies technically equivalent streams with different bytes as :equivalent_streams" do
      dir = Path.join(System.tmp_dir!(), "mw_cmp_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      a = Path.join(dir, "a.mp4")
      b = Path.join(dir, "b.mp4")
      File.write!(a, "version one bytes")
      File.write!(b, "version two bytes slightly different")

      probe_a = %{
        format: %{"duration" => "120.0"},
        video: %{
          "width" => 3840,
          "height" => 2160,
          "avg_frame_rate" => "25/1",
          "codec_name" => "vp9",
          "bit_rate" => "16926100",
          "color_transfer" => "bt709"
        },
        audio: %{"codec_name" => "opus", "channels" => 2}
      }

      probe_b = %{
        format: %{"duration" => "120.1"},
        video: %{
          "width" => 3840,
          "height" => 2160,
          "avg_frame_rate" => "25/1",
          "codec_name" => "vp9",
          "bit_rate" => "16928000",
          "color_transfer" => "bt709"
        },
        audio: %{"codec_name" => "opus", "channels" => 2}
      }

      assert VersionComparison.classify(a, b, probe_a, probe_b) == :equivalent_streams
    end

    test "classifies differing codec or significant bitrate change as :different" do
      dir = Path.join(System.tmp_dir!(), "mw_cmp_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      a = Path.join(dir, "a.mp4")
      b = Path.join(dir, "b.mp4")
      File.write!(a, "one")
      File.write!(b, "two")

      probe_a = %{
        format: %{"duration" => "120.0"},
        video: %{
          "width" => 1920,
          "height" => 1080,
          "avg_frame_rate" => "30/1",
          "codec_name" => "vp9",
          "bit_rate" => "15000000"
        },
        audio: %{"codec_name" => "aac", "channels" => 2}
      }

      probe_b = %{
        format: %{"duration" => "120.0"},
        video: %{
          "width" => 1920,
          "height" => 1080,
          "avg_frame_rate" => "30/1",
          "codec_name" => "av1",
          "bit_rate" => "25000000"
        },
        audio: %{"codec_name" => "opus", "channels" => 2}
      }

      assert VersionComparison.classify(a, b, probe_a, probe_b) == :different
    end
  end

  describe "MediaWatch.promote_current_version/3" do
    test "replaces published saved original while preserving watch window and logging an event" do
      media_root = "/tmp/test/media"
      dir = Path.join(media_root, "mw_promote_#{System.unique_integer([:positive])}")
      media_path = Path.join(dir, "video.mp4")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      File.write!(media_path, "original content v1")

      source = source_fixture(%{watch_window_days: 30})
      item = media_item_fixture(%{source_id: source.id, media_filepath: media_path})
      source = Repo.preload(source, :media_profile)
      {:ok, watch} = MediaWatch.enroll_on_first_completion(item, source)
      item = item |> Ecto.Changeset.change(media_downloaded_at: DateTime.utc_now(:second)) |> Repo.update!()

      {:ok, %{manifest_path: manifest_path}} = OriginalArchive.publish(watch, item)

      watch =
        watch
        |> Ecto.Changeset.change(archive_state: "published", original_manifest_path: manifest_path)
        |> Repo.update!()

      on_exit(fn -> File.rm_rf(OriginalArchive.archive_directory(watch.id)) end)

      # Replace the active file with v2
      File.write!(media_path, "upgraded content v2 much better")

      {:ok, token} = MediaWatch.promote_current_version_confirmation(watch)
      old_started = watch.started_at
      old_ends = watch.ends_at

      assert {:ok, updated_watch} = MediaWatch.promote_current_version(item, token)
      assert updated_watch.started_at == old_started
      assert updated_watch.ends_at == old_ends
      assert is_nil(updated_watch.released_at)

      # Verify the archived media file now holds v2
      {:ok, archived_media_path} = OriginalArchive.file(updated_watch, "media")
      assert File.read!(archived_media_path) == "upgraded content v2 much better"

      # Verify promotion event recorded
      events =
        Repo.all(from e in MediaWatchEvent, where: e.media_watch_id == ^watch.id and e.kind == "original_promoted")

      assert length(events) == 1
    end
  end

  defp classify(active, original), do: VersionComparison.classify(nil, nil, active, original)

  defp audio_probe(audio \\ %{}, format \\ %{}) do
    %{
      format: Map.merge(%{"duration" => "120.0", "size" => "1920000"}, format),
      video: %{},
      audio: Map.merge(%{"codec_name" => "opus", "channels" => 2, "bit_rate" => "128000"}, audio)
    }
  end
end
