defmodule Pinchflat.SlowIndexing.PlaylistCheckCache do
  @moduledoc """
  Remembers the publication date of every video yt-dlp has checked in a playlist source.

  Playlists can be in any order, so indexing can't stop at the first old video. Knowing
  which videos are too old lets scheduled runs skip them without fetching them again.
  Stored as `<video id> <YYYYMMDD>` lines. Losing the file only makes the next run slower.
  """

  require Logger

  alias Pinchflat.Utils.FilesystemUtils

  @line_format ~r/^(\S+) (\d{8})$/m

  @doc """
  Merges the `<id> <date>` lines yt-dlp wrote to `checked_filepath` into the source's cache.

  Returns the number of videos checked in this run.
  """
  def record(source, checked_filepath) do
    contents = read(checked_filepath)
    checked = parse(contents)

    if map_size(checked) > 0 do
      lines = Enum.map(Map.merge(parse(read(path(source))), checked), fn {id, date} -> "#{id} #{date}\n" end)

      case FilesystemUtils.write_p(path(source), lines) do
        :ok -> :ok
        {:error, reason} -> Logger.warning("Unable to save playlist check cache: #{inspect(reason)}")
      end
    end

    # Videos without an upload date aren't cached, but were still checked.
    length(String.split(contents, "\n", trim: true))
  end

  @doc """
  Returns the IDs of cached videos published before `date`.
  """
  def ids_published_before(source, %Date{} = date) do
    boundary = Calendar.strftime(date, "%Y%m%d")

    for {id, published} <- parse(read(path(source))), published < boundary, do: id
  end

  @doc """
  Removes the source's cache.
  """
  def delete(source), do: File.rm(path(source))

  defp path(source) do
    Path.join([Application.get_env(:pinchflat, :metadata_directory), "playlist_check_cache", "#{source.uuid}.txt"])
  end

  defp read(filepath) do
    case File.read(filepath) do
      {:ok, contents} -> contents
      {:error, _} -> ""
    end
  end

  defp parse(contents) do
    @line_format
    |> Regex.scan(contents, capture: :all_but_first)
    |> Map.new(fn [id, date] -> {id, date} end)
  end
end
