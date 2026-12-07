defmodule Pinchflat.FastIndexing.YoutubeRss do
  @moduledoc """
  Methods for interacting with YouTube RSS feeds for fast indexing
  """

  require Logger

  alias Pinchflat.Sources.Source
  alias Pinchflat.FastIndexing.YoutubeBehaviour

  @behaviour YoutubeBehaviour

  @doc """
  Determines if the YouTube RSS feed is enabled for fast indexing. Used to satisfy
  the `YoutubeBehaviour` behaviour.

  Returns true
  """
  @impl YoutubeBehaviour
  def enabled?(), do: true

  @doc """
  RSS feeds don't use API keys, so this always returns :ok.
  Used to satisfy the `YoutubeBehaviour` behaviour.

  Returns :ok
  """
  @impl YoutubeBehaviour
  def test_api_key(_api_key), do: :ok

  @doc """
  Fetches the recent media IDs from a YouTube RSS feed for a given source.

  Returns {:ok, [binary()]} | {:error, binary()}
  """
  @impl YoutubeBehaviour
  def get_recent_media_ids(%Source{} = source) do
    Logger.debug("Fetching recent media IDs from YouTube RSS feed for source: #{source.collection_id}")

    case http_client().get(rss_url_for_source(source)) do
      {:ok, response} ->
        media_ids =
          response
          |> to_string()
          |> parse_media_ids(source)

        Logger.debug("Media ids fetched from RSS: #{inspect(media_ids)}")

        {:ok, media_ids}

      {:error, _reason} ->
        {:error, "Failed to fetch RSS feed"}
    end
  end

  # Don't get on me about using regex to search XML.
  # The content is known, well-formed, and simple.
  defp parse_media_ids(response, source) do
    items =
      case Regex.scan(~r/<entry\b[^>]*>(.*?)<\/entry>/s, response) do
        [] ->
          # Bare <yt:videoId> fragments (used in simple test fixtures) have no <entry> wrapper.
          ~r/<yt:videoId>(.*?)<\/yt:videoId>/s
          |> Regex.scan(response)
          |> Enum.map(fn [_, id] -> {id, nil} end)

        entries ->
          Enum.map(entries, fn [_, entry_xml] ->
            id = first_tag_value(entry_xml, ~r/<yt:videoId>(.*?)<\/yt:videoId>/s)
            published = first_tag_value(entry_xml, ~r/<published>(.*?)<\/published>/s)
            {id, published}
          end)
      end

    items
    |> Enum.reject(fn {id, published} ->
      is_nil(id) or Source.before_index_cutoff?(source, published)
    end)
    |> Enum.map(fn {id, _published} -> String.trim(id) end)
    |> Enum.filter(&(String.length(&1) > 0))
    |> Enum.uniq()
  end

  defp first_tag_value(xml, regex) do
    case Regex.run(regex, xml) do
      [_, value] -> String.trim(value)
      _ -> nil
    end
  end

  defp rss_url_for_source(source) do
    case source.collection_type do
      :channel -> "https://www.youtube.com/feeds/videos.xml?channel_id=#{source.collection_id}"
      :playlist -> "https://www.youtube.com/feeds/videos.xml?playlist_id=#{source.collection_id}"
    end
  end

  defp http_client do
    Application.get_env(:pinchflat, :http_client, Pinchflat.HTTP.HTTPClient)
  end
end
