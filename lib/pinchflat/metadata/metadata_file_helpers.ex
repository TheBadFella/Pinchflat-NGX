defmodule Pinchflat.Metadata.MetadataFileHelpers do
  @moduledoc """
  Provides methods for creating/downloading/storing related metadata
  out-of-band of the normal yt-dlp backend process.

  The idea is that I don't want to craft a complicated yt-dlp command,
  instead focusing on downloading the media as the user wants it then
  I can use the result of that here to grab the additional information
  needed
  """

  alias Pinchflat.Downloading.DownloadError
  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Sources
  alias Pinchflat.Sources.Source
  alias Pinchflat.Utils.FilesystemUtils

  alias Pinchflat.YtDlp.Media, as: YtDlpMedia

  @doc """
  Returns the directory where metadata for a database record should be stored.

  Returns binary()
  """
  def metadata_directory_for(database_record) do
    metadata_directory = Application.get_env(:pinchflat, :metadata_directory)
    record_table_name = database_record.__meta__.source

    Path.join([
      metadata_directory,
      record_table_name,
      to_string(database_record.id)
    ])
  end

  @doc """
  Compresses and stores metadata for a media item, returning the filepath.

  Returns binary()
  """
  def compress_and_store_metadata_for(database_record, metadata_map, opts \\ []) do
    filepath = generate_filepath_for(database_record, "metadata.json.gz")
    write_path = incoming_path(filepath, opts)
    {:ok, json} = Phoenix.json_library().encode(metadata_map)

    :ok = FilesystemUtils.write_p!(write_path, json, [:compressed])

    filepath
  end

  @doc """
  Returns the path a watched replacement writes to before its atomic swap.

  A `:suffix` option redirects the write beside the destination so no active file
  is displaced outside the replacement's write reservation.
  """
  def incoming_path(path, opts) do
    case Keyword.get(opts, :suffix) do
      nil -> path
      suffix -> path <> suffix
    end
  end

  @doc """
  Reads and decodes compressed metadata from a filepath.

  Returns {:ok, map()} | {:error, any}
  """
  def read_compressed_metadata(filepath) do
    # Read the decompressed bytes verbatim. `IO.read` on a non-utf8 device
    # reinterprets each raw byte as a latin1 codepoint and re-encodes it as
    # UTF-8, double-encoding every non-ASCII character (an emoji title comes
    # back as mojibake). `IO.binread` returns the stored UTF-8 bytes as-is for
    # Jason to decode.
    {:ok, json} = File.open(filepath, [:read, :compressed, :binary], &IO.binread(&1, :eof))

    Phoenix.json_library().decode(json)
  end

  @thumbnail_extensions ~w(.jpg .jpeg .webp .png)

  @doc """
  Downloads and stores a thumbnail for a media item, returning the filepath.
  Chooses the highest quality thumbnail available and applies the media profile's
  `thumbnail_format` setting (`:jpg`, `:webp`, or `:native`).

  Returns nil if no thumbnail is available or if yt-dlp encounters an error

  Returns binary() | nil
  """
  def download_and_store_thumbnail_for(media_item_with_preloads, opts \\ []) do
    format = thumbnail_format_for(media_item_with_preloads)

    yt_dlp_filepath =
      media_item_with_preloads
      |> generate_filepath_for("thumbnail.%(ext)s")
      |> incoming_path(opts)

    command_opts =
      [output: yt_dlp_filepath] ++
        DownloadOptionBuilder.build_youtube_options_for(media_item_with_preloads)

    source = media_item_with_preloads.source
    use_cookies = Sources.use_cookies?(source, :metadata)
    url = media_item_with_preloads.original_url

    result =
      Sources.with_cookie_options(source, :metadata, fn cookie_opts ->
        thumb_opts = Keyword.put(cookie_opts, :convert_thumbnail, format)

        case YtDlpMedia.download_thumbnail(url, command_opts, thumb_opts) do
          {:error, message, _status} = err when not use_cookies ->
            if Sources.use_cookies?(source, :error_recovery) and
                 source.player_client not in Source.cookie_incompatible_player_clients() and
                 DownloadError.cookie_recoverable?(message) do
              YtDlpMedia.download_thumbnail(url, command_opts, use_cookies: true, convert_thumbnail: format)
            else
              err
            end

          result ->
            result
        end
      end)

    case result do
      {:ok, _} -> resolve_downloaded_thumbnail_path(media_item_with_preloads, format, opts)
      _ -> nil
    end
  end

  defp thumbnail_format_for(media_item) do
    case media_item do
      %{source: %{media_profile: %{thumbnail_format: format}}} when format in [:jpg, :webp, :native] ->
        format

      _ ->
        :jpg
    end
  end

  defp resolve_downloaded_thumbnail_path(media_item, format, opts) do
    suffix = Keyword.get(opts, :suffix, "")
    expected_ext = Pinchflat.Profiles.MediaProfile.thumbnail_extension(%{thumbnail_format: format})

    if expected_ext do
      generate_filepath_for(media_item, "thumbnail#{expected_ext}")
    else
      base = generate_filepath_for(media_item, "thumbnail")

      @thumbnail_extensions
      |> Enum.map(fn ext -> {base <> ext, base <> ext <> suffix} end)
      |> Enum.filter(fn {_canonical, written} -> File.exists?(written) end)
      |> Enum.sort_by(
        fn {_canonical, written} ->
          case File.stat(written, time: :posix) do
            {:ok, stat} -> stat.mtime
            _ -> 0
          end
        end,
        :desc
      )
      |> case do
        [{canonical, _written} | _] -> canonical
        [] -> generate_filepath_for(media_item, "thumbnail.jpg")
      end
    end
  end

  @doc "Creates internal artwork from a staged local video without contacting its provider."
  def store_local_thumbnail_for(media_item, media_path) do
    target = generate_filepath_for(media_item, "thumbnail.jpg")
    temporary = target <> ".wayback-" <> Ecto.UUID.generate() <> ".jpg"
    File.mkdir_p!(Path.dirname(target))

    try do
      with timeout when is_binary(timeout) <- System.find_executable("timeout"),
           {_, 0} <-
             System.cmd(
               timeout,
               [
                 "10s",
                 "ffmpeg",
                 "-v",
                 "error",
                 "-protocol_whitelist",
                 "file,pipe",
                 "-i",
                 media_path,
                 "-frames:v",
                 "1",
                 "-vf",
                 "scale=640:-2",
                 temporary
               ],
               stderr_to_stdout: true
             ),
           :ok <- File.rename(temporary, target) do
        {:ok, target}
      else
        _ -> {:error, :archive_thumbnail_unavailable}
      end
    after
      File.rm(temporary)
    end
  end

  @doc """
  Parses an upload date from the YYYYMMDD string returned in yt-dlp metadata
  and returns a DateTime struct, appending a time of 00:00:00Z.

  Returns DateTime.t()
  """
  def parse_upload_date(upload_date) do
    <<year::binary-size(4)>> <> <<month::binary-size(2)>> <> <<day::binary-size(2)>> = upload_date

    case DateTime.from_iso8601("#{year}-#{month}-#{day}T00:00:00Z") do
      {:ok, datetime, _} -> datetime
      _ -> raise "Invalid upload date: #{upload_date}"
    end
  end

  @series_root_marker "__PINCHFLAT_SERIES_ROOT__"

  @doc """
  Sentinel token placed in an output path template to locate the series directory.
  """
  def series_root_marker, do: @series_root_marker

  @doc """
  Attempts to determine the series directory from a media filepath.
  The series directory is the "root" directory for a given source
  which should contain all the season-level folders of that source.

  Used for determining where to store things like NFO data and banners
  for media center apps. Not useful without a media center app.

  Returns {:ok, binary()} | {:error, :indeterminable}
  """
  def series_directory_from_media_filepath(media_filepath) do
    if String.contains?(media_filepath, series_root_marker()) do
      [series_dir | _] = String.split(media_filepath, series_root_marker())
      {:ok, String.trim_trailing(series_dir, "/")}
    else
      # Matches "s" or "season" (case-insensitive)
      # followed by an optional non-word character (. or _ or <space>, etc)
      # followed by at least one digit
      # followed immediately by the end of the string
      # Example matches: s1, s.1, s01 season 1, Season.01, Season_1, Season 1, Season1
      # Example non-matches: s01e01, season, series 1,
      season_regex = ~r/^s(eason)?(\W|_)?\d{1,}$/i

      {series_directory, found_series_directory} =
        media_filepath
        |> Path.split()
        |> Enum.reduce_while({[], false}, fn part, {directory_acc, _} ->
          if String.match?(part, season_regex) do
            {:halt, {directory_acc, true}}
          else
            {:cont, {directory_acc ++ [part], false}}
          end
        end)

      if found_series_directory do
        {:ok, Path.join(series_directory)}
      else
        {:error, :indeterminable}
      end
    end
  end

  @doc """
  Attempts to determine the season and episode number from a media filepath.

  Returns {:ok, {binary(), binary()}} | {:error, :indeterminable}
  """
  def season_and_episode_from_media_filepath(media_filepath) do
    # matches s + 1 or more digits + e + 1 or more digits (case-insensitive)
    season_episode_regex = ~r/s(\d+)e(\d+)/i

    case Regex.scan(season_episode_regex, media_filepath) do
      [[_, season, episode] | _] -> {:ok, {season, episode}}
      _ -> {:error, :indeterminable}
    end
  end

  defp generate_filepath_for(database_record, filename) do
    Path.join([
      metadata_directory_for(database_record),
      filename
    ])
  end
end
