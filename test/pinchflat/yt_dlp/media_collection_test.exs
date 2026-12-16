defmodule Pinchflat.YtDlp.MediaCollectionTest do
  use Pinchflat.DataCase

  import Pinchflat.SourcesFixtures

  alias Pinchflat.YtDlp.Media
  alias Pinchflat.YtDlp.MediaCollection

  @channel_url "https://www.youtube.com/c/PinchflatTestChannel"
  @video_url "https://www.youtube.com/watch?v=72maj9FLQZI"

  describe "get_media_attributes_for_collection/2" do
    test "returns a list of video attributes with no blank elements" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, source_attributes_return_fixture() <> "\n\n"}
      end)

      assert {:ok, [%Media{media_id: "video1"}, %Media{media_id: "video2"}, %Media{media_id: "video3"}]} =
               MediaCollection.get_media_attributes_for_collection(@channel_url)
    end

    test "normalizes availability for collection indexing" do
      output =
        Phoenix.json_library().encode!(%{
          id: "video1",
          title: "Video 1",
          original_url: "https://example.com/video1",
          live_status: "not_live",
          description: "desc1",
          aspect_ratio: 1.67,
          duration: 12.34,
          upload_date: "20210101",
          availability: "subscriber_only"
        })

      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, output}
      end)

      assert {:ok, [%Media{availability: :subscriber_only}]} =
               MediaCollection.get_media_attributes_for_collection(@channel_url)
    end

    test "passes the expected default args" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, opts, ot, _addl_opts ->
        assert opts == [:simulate, :skip_download, :ignore_no_formats_error, :no_warnings]
        assert ot == Media.indexing_output_template()

        {:ok, ""}
      end)

      assert {:ok, _} = MediaCollection.get_media_attributes_for_collection(@channel_url)
    end

    test "returns the error straight through when the command fails" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:error, "Big issue", 1}
      end)

      assert {:error, "Big issue", 1} = MediaCollection.get_media_attributes_for_collection(@channel_url)
    end

    test "passes long additional command options" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, opts, _ot, _addl_opts ->
        assert :foo in opts

        {:ok, ""}
      end)

      assert {:ok, _} = MediaCollection.get_media_attributes_for_collection(@channel_url, [:foo])
    end

    test "passes additional args to runner" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, _opts, _ot, addl_opts ->
        assert [{:output_filepath, filepath} | _] = addl_opts
        assert {:use_cookies, false} in addl_opts
        assert String.ends_with?(filepath, ".json")

        {:ok, ""}
      end)

      assert {:ok, _} = MediaCollection.get_media_attributes_for_collection(@channel_url)
    end

    test "supports an optional file_listener_handler that gets passed a filename" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, ""}
      end)

      current_self = self()

      handler = fn filename ->
        send(current_self, {:handler, filename})
      end

      assert {:ok, _} =
               MediaCollection.get_media_attributes_for_collection(@channel_url, [], file_listener_handler: handler)

      assert_receive {:handler, filename}
      assert String.ends_with?(filename, ".json")
    end

    test "gracefully handles partially failed responses" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_media_attributes_for_collection, _opts, _ot, _addl_opts ->
        {:ok, "INVALID\n\n" <> source_attributes_return_fixture() <> "\nINVALID\n"}
      end)

      assert {:ok, [%Media{media_id: "video1"}, %Media{media_id: "video2"}, %Media{media_id: "video3"}]} =
               MediaCollection.get_media_attributes_for_collection(@channel_url)
    end
  end

  describe "get_source_details/1" do
    test "fallback rejects an ambiguous channel and incomplete collection metadata" do
      for metadata <- [
            %{_type: "playlist", id: "UCowner", title: "Owner"},
            %{_type: "playlist", id: "UCowner"},
            %{},
            []
          ] do
        expect(YtDlpRunnerMock, :run, fn @channel_url, :get_source_details, _opts, _template, _addl -> {:ok, ""} end)

        expect(YtDlpRunnerMock, :run, fn @channel_url, :get_source_metadata, _opts, _template, _addl ->
          {:ok, Jason.encode!(metadata)}
        end)

        assert {:error, :invalid_collection_metadata} = MediaCollection.get_source_details(@channel_url)
      end
    end

    test "blank playlist inspection falls back to bounded collection metadata with the same cookie options" do
      url = "https://www.youtube.com/playlist?list=WL"
      expect(YtDlpRunnerMock, :run, fn ^url, :get_source_details, _opts, _template, _addl -> {:ok, " \n"} end)

      expect(YtDlpRunnerMock, :run, fn ^url, :get_source_metadata, opts, "playlist:%()j", addl ->
        assert opts[:playlist_items] == 0
        assert addl[:use_cookies]
        {:ok, Jason.encode!(%{_type: "playlist", id: "WL", title: "Watch Later", entries: []})}
      end)

      assert {:ok, %{playlist_id: "WL", playlist_name: "Watch Later", filepath: nil}} =
               MediaCollection.get_source_details(url, [], use_cookies: true)
    end

    test "fallback refuses metadata for a different playlist" do
      url = "https://www.youtube.com/playlist?list=WL"
      expect(YtDlpRunnerMock, :run, fn ^url, :get_source_details, _opts, _template, _addl -> {:ok, ""} end)

      expect(YtDlpRunnerMock, :run, fn ^url, :get_source_metadata, _opts, _template, _addl ->
        {:ok, Jason.encode!(%{_type: "playlist", id: "PLwrong", title: "Wrong playlist", entries: []})}
      end)

      assert {:error, :invalid_collection_metadata} = MediaCollection.get_source_details(url)
    end

    test "empty channel metadata keeps Channel detection instead of becoming a Playlist" do
      expect(YtDlpRunnerMock, :run, fn @channel_url, :get_source_details, _opts, _template, _addl -> {:ok, ""} end)

      expect(YtDlpRunnerMock, :run, fn @channel_url, :get_source_metadata, _opts, _template, _addl ->
        {:ok,
         Jason.encode!(%{
           _type: "playlist",
           id: "UCowner",
           title: "Owner",
           channel_id: "UCowner",
           channel: "Owner",
           entries: []
         })}
      end)

      assert {:ok, %{detected_type: :channel, channel_id: "UCowner", filepath: nil}} =
               MediaCollection.get_source_details(@channel_url)
    end

    test "identifies a channel when only the collection has channel metadata" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl_opts ->
        Phoenix.json_library().encode(%{
          playlist_channel: "Channel owner",
          playlist_channel_id: "UCowner",
          playlist_id: "UCowner",
          playlist_title: "Channel owner - Videos",
          filename: "/tmp/test/media/video.mp4"
        })
      end)

      assert {:ok,
              %{
                detected_type: :channel,
                channel_id: "UCowner",
                channel_name: "Channel owner",
                filepath: "/tmp/test/media/video.mp4"
              }} = MediaCollection.get_source_details(@channel_url)
    end

    test "uses the collection channel identity when the first entry omits channel_id" do
      output_template =
        "/youtube/%(channel,playlist_channel)S [%(channel_id,playlist_channel_id)S]/Season %(upload_date>%Y)S/%(title)S.%(ext)S"

      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl_opts ->
        Phoenix.json_library().encode(%{
          playlist_channel: "Channel owner",
          playlist_channel_id: "UCowner",
          playlist_id: "UCowner",
          playlist_title: "Channel owner - Videos",
          filename: "/youtube/Channel owner [UCowner]/Season 2024/First Video.mp4"
        })
      end)

      assert {:ok,
              %{
                detected_type: :channel,
                channel_id: "UCowner",
                channel_name: "Channel owner",
                filepath: "/youtube/Channel owner [UCowner]/Season 2024/First Video.mp4"
              }} = MediaCollection.get_source_details(@channel_url, output: output_template)
    end

    test "prefers the collection owner over the first video's channel" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl_opts ->
        Phoenix.json_library().encode(%{
          channel: "Video uploader",
          channel_id: "UCvideo",
          playlist_channel: "Channel owner",
          playlist_channel_id: "UCowner",
          playlist_id: "UCowner",
          playlist_title: "Channel owner - Videos"
        })
      end)

      assert {:ok, %{detected_type: :channel, channel_id: "UCowner", channel_name: "Channel owner"}} =
               MediaCollection.get_source_details(@channel_url)
    end

    test "keeps a genuine playlist distinct from its owner without video channel metadata" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl_opts ->
        Phoenix.json_library().encode(%{
          playlist_channel: "Playlist owner",
          playlist_channel_id: "UCowner",
          playlist_id: "PLcollection",
          playlist_title: "A playlist"
        })
      end)

      assert {:ok, %{detected_type: :playlist, channel_id: "UCowner", playlist_id: "PLcollection"}} =
               MediaCollection.get_source_details("https://www.youtube.com/playlist?list=PLcollection")
    end

    test "returns a map with data on success" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl_opts ->
        Phoenix.json_library().encode(%{
          channel: "PinchflatTestChannel",
          channel_id: "UCQH2",
          playlist_id: "PLQH2",
          playlist_title: "PinchflatTestChannel - Videos"
        })
      end)

      assert {:ok, res} = MediaCollection.get_source_details(@channel_url)

      assert %{
               channel_id: "UCQH2",
               channel_name: "PinchflatTestChannel",
               playlist_id: "PLQH2",
               playlist_name: "PinchflatTestChannel - Videos"
             } = res
    end

    test "passes the expected args to the runner" do
      expect(YtDlpRunnerMock, :run, fn @channel_url, :get_source_details, opts, ot, _addl_opts ->
        assert opts == [:simulate, :skip_download, :ignore_no_formats_error, playlist_end: 1]

        assert ot ==
                 "%(.{channel,channel_id,playlist_id,playlist_title,playlist_channel,playlist_channel_id,filename})j"

        {:ok, "{}"}
      end)

      assert {:ok, _} = MediaCollection.get_source_details(@channel_url)
    end

    test "passes custom args to the runner" do
      expect(YtDlpRunnerMock, :run, fn @channel_url, :get_source_details, opts, _ot, _addl_opts ->
        assert {:foo, :bar} in opts

        {:ok, "{}"}
      end)

      assert {:ok, _} = MediaCollection.get_source_details(@channel_url, foo: :bar)
    end

    test "passes additional args to the runner" do
      expect(YtDlpRunnerMock, :run, fn @channel_url, :get_source_details, _opts, _ot, addl_opts ->
        assert {:use_cookies, true} in addl_opts

        {:ok, "{}"}
      end)

      assert {:ok, _} = MediaCollection.get_source_details(@channel_url, [], use_cookies: true)
    end

    test "returns an error if the runner returns an error" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl_opts -> {:error, "Big issue", 1} end)

      assert {:error, "Big issue", 1} = MediaCollection.get_source_details(@channel_url)
    end

    test "returns an error if the output is not JSON" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl_opts -> {:ok, "Not JSON"} end)

      assert {:error, "Error decoding JSON response"} = MediaCollection.get_source_details(@channel_url)
    end

    test "returns video details for direct video URLs" do
      expect(YtDlpRunnerMock, :run, fn @video_url, :get_source_details, opts, ot, _addl_opts ->
        assert :no_playlist in opts
        assert ot == "%(.{id,title,channel,channel_id,playlist_id,playlist_title,filename})j"

        Phoenix.json_library().encode(%{
          id: "72maj9FLQZI",
          title: "One-Off Video",
          channel: "PinchflatTestChannel",
          channel_id: "UCQH2",
          playlist_id: nil,
          playlist_title: nil,
          filename: "/tmp/test/media/one-off.mp4"
        })
      end)

      assert {:ok, res} = MediaCollection.get_source_details(@video_url)

      assert %{
               source_type: :video,
               video_id: "72maj9FLQZI",
               video_title: "One-Off Video",
               channel_id: "UCQH2",
               channel_name: "PinchflatTestChannel",
               filepath: "/tmp/test/media/one-off.mp4"
             } = res
    end

    test "explicit video inspection uses no-playlist and preserves video metadata" do
      expect(YtDlpRunnerMock, :run, fn @video_url, :get_source_details, opts, _ot, addl_opts ->
        assert :no_playlist in opts
        refute Keyword.has_key?(addl_opts, :source_type)

        {:ok,
         Phoenix.json_library().encode!(%{
           id: "72maj9FLQZI",
           title: "One-Off Video",
           channel: "PinchflatTestChannel",
           channel_id: "UCQH2",
           playlist_id: nil,
           playlist_title: nil,
           filename: "/tmp/test/media/one-off.mp4"
         })}
      end)

      assert {:ok, %{detected_type: :video}} =
               MediaCollection.get_source_details(@video_url, [], source_type: :video)
    end

    test "rejects an obvious channel or playlist URL selected as a video before inspection" do
      assert {:error, "URL is not a single video"} =
               MediaCollection.get_source_details(@channel_url, [], source_type: :video)
    end
  end

  describe "get_translated_titles/3" do
    test "passes the expected default args to the runner" do
      expect(YtDlpRunnerMock, :run, fn @channel_url, :get_translated_titles, opts, template, addl_opts ->
        assert opts == [:flat_playlist, :skip_download, {:extractor_args, "youtube:lang=de"}]
        assert template == "%(.{id,title})j"
        assert addl_opts == []

        {:ok, ""}
      end)

      assert {:ok, %{}} = MediaCollection.get_translated_titles(@channel_url, "de")
    end

    test "appends command options such as playlist_end and preserves existing extractor args" do
      expect(YtDlpRunnerMock, :run, fn @channel_url, :get_translated_titles, opts, _template, addl_opts ->
        assert opts == [
                 :flat_playlist,
                 :skip_download,
                 {:extractor_args, "youtube:player-client=android;lang=de"},
                 playlist_end: 5
               ]

        assert addl_opts == []

        {:ok, ""}
      end)

      assert {:ok, %{}} =
               MediaCollection.get_translated_titles(
                 @channel_url,
                 "de",
                 [playlist_end: 5],
                 extractor_args: "youtube:player-client=android"
               )
    end

    test "parses multiple JSON lines into a map of media id to title" do
      output =
        [
          ~s({"id":"video1","title":"Titel Eins"}),
          ~s({"id":"video2","title":"Titel Zwei"})
        ]
        |> Enum.join("\n")

      expect(YtDlpRunnerMock, :run, fn _url, :get_translated_titles, _opts, _template, _addl ->
        {:ok, output}
      end)

      assert {:ok, %{"video1" => "Titel Eins", "video2" => "Titel Zwei"}} =
               MediaCollection.get_translated_titles(@channel_url, "de")
    end

    test "skips blank lines, malformed JSON, and objects missing id or title" do
      output =
        [
          "",
          "   ",
          "not json",
          ~s({"id":"video1","title":"Titel Eins"}),
          ~s({"title":"No id"}),
          ~s({"id":"video2"}),
          ~s({"id":123,"title":"Numeric id"}),
          ~s({"id":"video3","title":456}),
          ~s({}),
          ~s({"id":"video4","title":"Titel Vier"})
        ]
        |> Enum.join("\n")

      expect(YtDlpRunnerMock, :run, fn _url, :get_translated_titles, _opts, _template, _addl ->
        {:ok, output}
      end)

      assert {:ok, %{"video1" => "Titel Eins", "video4" => "Titel Vier"}} =
               MediaCollection.get_translated_titles(@channel_url, "de")
    end

    test "returns an error if the runner returns an error" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_translated_titles, _opts, _template, _addl ->
        {:error, "Big issue", 1}
      end)

      assert {:error, _} = MediaCollection.get_translated_titles(@channel_url, "de")
    end
  end

  describe "get_source_metadata/1" do
    test "single-video metadata is printed at the video stage" do
      url = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"

      expect(YtDlpRunnerMock, :run, fn ^url, :get_source_metadata, opts, template, _addl ->
        assert :no_playlist in opts
        if template == "%()j", do: {:ok, ~s({"title":"Owned video"})}, else: {:ok, ""}
      end)

      assert {:ok, %{"title" => "Owned video"}} =
               MediaCollection.get_source_metadata(url, [:no_playlist, playlist_items: 1])
    end

    test "returns a map with data on success" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_metadata, _opts, _ot, _addl_opts ->
        Phoenix.json_library().encode(%{channel: "PinchflatTestChannel"})
      end)

      assert {:ok, res} = MediaCollection.get_source_metadata(@channel_url, playlist_items: 0)

      assert %{"channel" => "PinchflatTestChannel"} = res
    end

    test "passes the expected args to the backend runner" do
      expect(YtDlpRunnerMock, :run, fn @channel_url, :get_source_metadata, opts, ot, _addl_opts ->
        assert opts == [:skip_download, playlist_items: 0]
        assert ot == "playlist:%()j"

        {:ok, "{}"}
      end)

      assert {:ok, _} = MediaCollection.get_source_metadata(@channel_url, playlist_items: 0)
    end

    test "passes additional args to the runner" do
      expect(YtDlpRunnerMock, :run, fn @channel_url, :get_source_metadata, _opts, _ot, addl_opts ->
        assert {:use_cookies, true} in addl_opts

        {:ok, "{}"}
      end)

      assert {:ok, _} = MediaCollection.get_source_metadata(@channel_url, [playlist_items: 0], use_cookies: true)
    end

    test "passes custom args to the runner" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_metadata, opts, _ot, _addl_opts ->
        assert opts == [:skip_download, playlist_items: 1, real_opt: :yup]

        {:ok, "{}"}
      end)

      assert {:ok, _} = MediaCollection.get_source_metadata(@channel_url, playlist_items: 1, real_opt: :yup)
    end

    test "blows up if you pass addl opts but don't pass playlist items" do
      assert_raise KeyError, fn ->
        MediaCollection.get_source_metadata(@channel_url, real_opt: :yup)
      end
    end

    test "returns an error if the runner returns an error" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_metadata, _opts, _ot, _addl_opts ->
        {:error, "Big issue", 1}
      end)

      assert {:error, "Big issue", 1} = MediaCollection.get_source_metadata(@channel_url, playlist_items: 0)
    end

    test "returns an error if the output is not JSON" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_metadata, _opts, _ot, _addl_opts -> {:ok, "Not JSON"} end)

      assert {:error, "Error decoding JSON response"} =
               MediaCollection.get_source_metadata(@channel_url, playlist_items: 0)
    end
  end
end
