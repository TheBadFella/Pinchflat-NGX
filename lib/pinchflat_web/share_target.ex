defmodule PinchflatWeb.ShareTarget do
  @moduledoc """
  Turns the fields Android's share sheet sends to the installed web app into
  New Source form prefill parameters.

  Apps disagree on where they put the link (YouTube uses `text`), so the first
  http(s) URL in `url`, `text` or `title` wins. YouTube links get the same
  canonical URL and source type the quick-add userscript uses.
  """

  alias Pinchflat.YoutubeBrowser.UrlParser

  @youtube_hosts ~w(youtube.com www.youtube.com m.youtube.com music.youtube.com youtu.be)
  # Mixes, Watch Later and Liked Videos are per-account lists, not shareable playlists.
  @personal_playlist ~r/^(RD|WL|LL)/
  @url_regex ~r{https?://[^\s<>"']+}i
  @trailing_punctuation ~r/[.,;:!?)\]]+$/
  @max_name_length 200

  @doc """
  Builds the query parameters for `/sources/new` from share sheet params.

  Returns `{:ok, map}` with `original_url` and, where known, `source_type` and
  `custom_name`, or `:error` when the shared data contains no web link.
  """
  @spec new_source_params(map()) :: {:ok, map()} | :error
  def new_source_params(params) when is_map(params) do
    case shared_url(params) do
      nil ->
        :error

      url ->
        {original_url, source_type} = classify(url)

        prefill =
          %{"original_url" => original_url, "download_members_only_media" => "false"}
          |> maybe_put("source_type", source_type)
          |> maybe_put("custom_name", shared_name(params["title"]))

        {:ok, prefill}
    end
  end

  defp shared_url(params) do
    ["url", "text", "title"]
    |> Enum.map(&params[&1])
    |> Enum.find_value(&first_url/1)
  end

  defp first_url(value) when is_binary(value) do
    case Regex.run(@url_regex, value) do
      [url] -> String.replace(url, @trailing_punctuation, "")
      _ -> nil
    end
  end

  defp first_url(_value), do: nil

  defp classify(url) do
    case UrlParser.parse(url) do
      {:ok, %{canonical_url: canonical_url}} -> {canonical_url, "video"}
      {:error, _reason} -> classify_collection(url)
    end
  end

  defp classify_collection(url) do
    uri = URI.parse(url)

    if youtube_host?(uri.host) do
      youtube_collection(uri) || {url, nil}
    else
      {url, nil}
    end
  end

  defp youtube_collection(%URI{path: path, query: query}) do
    list_id = query |> decode_query() |> Map.get("list")

    case String.split(path || "", "/", trim: true) do
      [page] when page in ["playlist", "watch"] -> playlist(list_id)
      ["@" <> _ = handle | _] -> {"https://www.youtube.com/#{handle}", "channel"}
      [kind, id | _] when kind in ["channel", "c", "user"] -> {"https://www.youtube.com/#{kind}/#{id}", "channel"}
      _ -> nil
    end
  end

  defp playlist(list_id) when is_binary(list_id) and list_id != "" do
    if Regex.match?(@personal_playlist, list_id) do
      nil
    else
      {"https://www.youtube.com/playlist?" <> URI.encode_query(%{"list" => list_id}), "playlist"}
    end
  end

  defp playlist(_list_id), do: nil

  defp decode_query(nil), do: %{}

  defp decode_query(query) do
    URI.decode_query(query)
  rescue
    ArgumentError -> %{}
  end

  defp youtube_host?(host) when is_binary(host), do: String.downcase(host) in @youtube_hosts
  defp youtube_host?(_host), do: false

  defp shared_name(title) when is_binary(title) do
    name =
      title
      |> String.trim()
      |> unwrap_watch_subject()
      |> String.replace(~r/\s*-\s*YouTube$/u, "")
      |> String.trim()

    cond do
      name == "" -> nil
      Regex.match?(@url_regex, name) -> nil
      String.length(name) > @max_name_length -> nil
      true -> name
    end
  end

  defp shared_name(_title), do: nil

  # Older YouTube builds share the subject as `Watch "Title" on YouTube`.
  defp unwrap_watch_subject(title) do
    case Regex.run(~r/^Watch "(.+)" on YouTube$/u, title) do
      [_, inner] -> inner
      _ -> title
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
