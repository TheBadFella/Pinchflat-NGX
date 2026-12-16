defmodule Pinchflat.SponsorBlock.Segments do
  @moduledoc "Gets and normalizes SponsorBlock mark intervals on a local video's time line."

  alias Pinchflat.HTTP.HTTPClient
  alias Pinchflat.Profiles.MediaProfile

  @base "https://sponsor.ajay.app/api/skipSegments"

  @doc """
  Returns {:ok, intervals} in milliseconds, or {:error, reason}.
  Segments with a different recorded video duration are discarded.
  """
  def fetch(video_id, categories, duration)
      when is_binary(video_id) and is_list(categories) and is_number(duration) and duration > 0 do
    supported = MediaProfile.sponsorblock_categories()

    if Regex.match?(~r/\A[A-Za-z0-9_-]{11}\z/, video_id) and categories != [] and categories -- supported == [] do
      params = URI.encode_query(%{"videoID" => video_id, "categories" => Jason.encode!(categories)})
      client = Application.get_env(:pinchflat, :http_client, HTTPClient)

      case client.get_with_response("#{@base}?#{params}", [], max_bytes: 128_000, receive_timeout: 5_000) do
        {:ok, %{status: 200, body: body}} -> parse(body, categories, duration)
        {:ok, %{status: 404}} -> {:ok, []}
        {:ok, %{status: status}} -> {:error, {:sponsorblock_http_status, status}}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid_sponsorblock_input}
    end
  end

  def fetch(_, _, _), do: {:error, :invalid_sponsorblock_input}

  defp parse(body, categories, duration) do
    case Jason.decode(body) do
      {:ok, records} when is_list(records) ->
        intervals = Enum.flat_map(records, &interval(&1, categories, duration))

        if records != [] and intervals == [],
          do: {:error, :no_usable_segments},
          else: {:ok, Enum.uniq(Enum.sort(intervals))}

      _ ->
        {:error, :invalid_sponsorblock_response}
    end
  end

  defp interval(
         %{"segment" => [from, to], "category" => category, "actionType" => "skip", "videoDuration" => recorded},
         categories,
         duration
       )
       when is_number(from) and is_number(to) and is_number(recorded) and from >= 0 and to > from and
              recorded >= 0 do
    if category in categories and to <= duration + 1 and (recorded == 0 or abs(recorded - duration) <= 1) do
      first = round(from * 1000)
      last = round(min(to, duration) * 1000)
      if last > first, do: [{first, last, category}], else: []
    else
      []
    end
  end

  defp interval(_, _, _), do: []
end
