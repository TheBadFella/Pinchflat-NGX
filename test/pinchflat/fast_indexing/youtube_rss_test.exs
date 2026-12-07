defmodule Pinchflat.FastIndexing.YoutubeRssTest do
  use Pinchflat.DataCase

  import Pinchflat.SourcesFixtures

  alias Pinchflat.FastIndexing.YoutubeRss

  setup do
    source = source_fixture()

    {:ok, source: source}
  end

  describe "enabled?/0" do
    test "returns true" do
      assert YoutubeRss.enabled?()
    end
  end

  describe "get_recent_media_ids/1" do
    test "calls the expected URL for channel sources" do
      source = source_fixture(collection_type: :channel, collection_id: "channel_id")

      expect(HTTPClientMock, :get, fn url ->
        assert url =~ "https://www.youtube.com/feeds/videos.xml?channel_id=#{source.collection_id}"

        {:ok, ""}
      end)

      assert {:ok, _} = YoutubeRss.get_recent_media_ids(source)
    end

    test "calls the expected URL for playlist sources" do
      source = source_fixture(collection_type: :playlist, collection_id: "playlist_id")

      expect(HTTPClientMock, :get, fn url ->
        assert url =~ "https://www.youtube.com/feeds/videos.xml?playlist_id=#{source.collection_id}"

        {:ok, ""}
      end)

      assert {:ok, _} = YoutubeRss.get_recent_media_ids(source)
    end

    test "returns an error if the HTTP request fails", %{source: source} do
      expect(HTTPClientMock, :get, fn _url -> {:error, ""} end)

      assert {:error, "Failed to fetch RSS feed"} = YoutubeRss.get_recent_media_ids(source)
    end

    test "returns the media IDs from the RSS feed", %{source: source} do
      expect(HTTPClientMock, :get, fn _url ->
        {:ok, "<yt:videoId>test_1</yt:videoId><yt:videoId>test_2</yt:videoId>"}
      end)

      assert {:ok, ["test_1", "test_2"]} = YoutubeRss.get_recent_media_ids(source)
    end

    test "strips whitespace from media IDs", %{source: source} do
      expect(HTTPClientMock, :get, fn _url ->
        {:ok, "<yt:videoId> test_1 </yt:videoId><yt:videoId> test_2 </yt:videoId>"}
      end)

      assert {:ok, ["test_1", "test_2"]} = YoutubeRss.get_recent_media_ids(source)
    end

    test "removes empty media IDs", %{source: source} do
      expect(HTTPClientMock, :get, fn _url ->
        {:ok, "<yt:videoId>test_1</yt:videoId><yt:videoId></yt:videoId>"}
      end)

      assert {:ok, ["test_1"]} = YoutubeRss.get_recent_media_ids(source)
    end

    test "removes duplicate media IDs", %{source: source} do
      expect(HTTPClientMock, :get, fn _url ->
        {:ok, "<yt:videoId>test_1</yt:videoId><yt:videoId>test_1</yt:videoId>"}
      end)

      assert {:ok, ["test_1"]} = YoutubeRss.get_recent_media_ids(source)
    end

    test "filters channel entries published strictly before index_cutoff_date while keeping boundary and unparseable dates" do
      channel = source_fixture(collection_type: :channel, collection_id: "UC_rss", index_cutoff_date: ~D[2026-12-01])

      rss_xml = """
      <feed>
        <published>2010-01-01T00:00:00+00:00</published>
        <entry>
          <yt:videoId>on_cutoff</yt:videoId>
          <published>2026-12-01T00:00:00+00:00</published>
        </entry>
        <entry>
          <yt:videoId>before_cutoff</yt:videoId>
          <published>2026-11-30T23:59:59+00:00</published>
        </entry>
        <entry>
          <yt:videoId>missing_date</yt:videoId>
        </entry>
        <entry>
          <yt:videoId>bad_date</yt:videoId>
          <published>invalid</published>
        </entry>
      </feed>
      """

      expect(HTTPClientMock, :get, fn _url -> {:ok, rss_xml} end)

      assert {:ok, ["on_cutoff", "missing_date", "bad_date"]} = YoutubeRss.get_recent_media_ids(channel)
    end
  end

  describe "test_api_key/1" do
    test "always returns :ok since RSS feeds don't use API keys" do
      assert :ok = YoutubeRss.test_api_key("anything")
      assert :ok = YoutubeRss.test_api_key("")
    end
  end
end
