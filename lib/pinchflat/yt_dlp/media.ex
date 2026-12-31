defmodule Pinchflat.YtDlp.Media do
  @moduledoc """
  Contains utilities for working with singular pieces of media
  """

  @availability_values ~w(public unlisted subscriber_only premium_only needs_auth private)a
  @availability_aliases %{"members-only" => :subscriber_only, "members_only" => :subscriber_only}

  @enforce_keys [
    :media_id,
    :title,
    :description,
    :original_url,
    :livestream,
    :short_form_content,
    :uploaded_at,
    :duration_seconds,
    :predicted_media_filepath
  ]

  defstruct [
    :media_id,
    :title,
    :description,
    :original_url,
    :livestream,
    :short_form_content,
    :uploaded_at,
    :duration_seconds,
    :playlist_index,
    :availability,
    :channel_id,
    :predicted_media_filepath
  ]

  require Logger

  alias __MODULE__
  alias Pinchflat.Sources
  alias Pinchflat.Repo
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.YtDlp.ResponseDecoder
  alias Pinchflat.Metadata.MetadataFileHelpers

  @doc """
  Downloads a single piece of media (and possibly its metadata) directly to its
  final destination. Returns the parsed JSON output from yt-dlp.

  Returns {:ok, map()} | {:skipped, binary()} | {:error, any, ...}. `{:skipped,
  message}` means yt-dlp intentionally filtered the media out before downloading
  it (for example `--datebefore` or `--match-filter`), so nothing was saved.
  """
  def download(url, command_opts \\ [], addl_opts \\ []) do
    all_command_opts = [:no_simulate] ++ command_opts

    with {:ok, output} <- backend_runner().run(url, :download, all_command_opts, "after_move:%()j", addl_opts) do
      ResponseDecoder.decode(output, :download)
    end
  end

  @doc """
  Determines if the media at the given URL is ready to be downloaded.
  Common examples of non-downloadable media are upcoming or in-progress live streams.

  Returns {:ok, :downloadable | {:live, timestamp} | :upcoming | :post_live} | {:error, any}
  """
  def get_downloadable_status(url, addl_opts \\ []) do
    get_downloadable_status(url, [], addl_opts)
  end

  @doc false
  def get_downloadable_status(url, command_opts, addl_opts) do
    action = :get_downloadable_status
    command_opts = [:simulate, :skip_download] ++ command_opts

    with {:ok, output} <-
           backend_runner().run(url, action, command_opts, "%(.{live_status,release_timestamp})j", addl_opts),
         {:ok, parsed_json} <- ResponseDecoder.decode(output, action) do
      parse_downloadable_status(parsed_json)
    end
  end

  @doc """
  Returns the filepath a download with these options would use, without downloading.

  Returns {:ok, binary()} | {:error, any, ...}.
  """
  def predict_filepath(url, command_opts, addl_opts) do
    action = :predict_filepath
    all_command_opts = [:simulate, :skip_download] ++ command_opts

    with {:ok, output} <- backend_runner().run(url, action, all_command_opts, "%(.{filename})j", addl_opts),
         {:ok, %{"filename" => filename}} when is_binary(filename) <- ResponseDecoder.decode(output, action) do
      {:ok, filename}
    else
      {:ok, _} -> {:error, :missing_filename}
      error -> error
    end
  end

  @doc """
  Downloads a thumbnail for a single piece of media. Usually used for
  downloading thumbnails for internal use

  Returns {:ok, ""} | {:error, any, ...}.
  """
  def download_thumbnail(url, command_opts \\ [], addl_opts \\ []) do
    {convert_format, addl_opts} = Keyword.pop(addl_opts, :convert_thumbnail, "jpg")

    convert_opts =
      case convert_format do
        val when val in [nil, false, :native, "native"] -> []
        format -> [convert_thumbnail: to_string(format)]
      end

    all_command_opts = [:no_simulate, :skip_download, :write_thumbnail] ++ convert_opts ++ command_opts

    # NOTE: it doesn't seem like this command actually returns anything in `after_move` since
    # we aren't downloading the main media file
    backend_runner().run(url, :download_thumbnail, all_command_opts, "after_move:%()j", addl_opts)
  end

  @doc """
  Downloads subtitles for a single piece of media without downloading the media
  itself. Used to backfill subtitle sidecars for already-downloaded media.

  Like `download_thumbnail/3`, this runs with `--skip-download`, so there is no
  media file move to trigger `after_move` output — yt-dlp writes the subtitle
  files and exits 0 with an empty response. The raw runner result is returned
  rather than decoded as JSON (decoding an empty response would fail even though
  the fetch succeeded).

  Returns {:ok, ""} | {:error, any, ...}.
  """
  def download_subtitles(url, command_opts \\ [], addl_opts \\ []) do
    all_command_opts = [:no_simulate, :skip_download, :write_subs, convert_subs: "srt"] ++ command_opts

    backend_runner().run(url, :download_subtitles, all_command_opts, "after_move:%()j", addl_opts)
  end

  @doc """
  Returns a map representing the media at the given URL.
  Optionally takes a list of additional command options to pass to yt-dlp
  or configuration-related options to pass to the runner.

  Returns {:ok, %Media{}} | {:error, any, ...}.
  """
  def get_media_attributes(url, command_opts \\ [], addl_opts \\ []) do
    all_command_opts = [:simulate, :skip_download] ++ command_opts
    source = Keyword.get(addl_opts, :source)
    addl_opts = Keyword.delete(addl_opts, :source)
    output_template = indexing_output_template(source)

    with {:ok, output} <-
           backend_runner().run(url, :get_media_attributes, all_command_opts, output_template, addl_opts),
         {:ok, parsed_json} <- ResponseDecoder.decode(output, :get_media_attributes) do
      {:ok, response_to_struct(parsed_json, source)}
    end
  end

  @doc """
  Renders the filename a media item would download to under the given output
  template, using a previously-stored info.json instead of the network. yt-dlp
  ignores positional URLs when `--load-info-json` is set, so the URL here is
  informational only (logging/debugging) — no request is made. Sanitization
  (`--windows-filenames`, the `restrict_filenames` setting) is applied by yt-dlp
  itself exactly as it would be on a real download.

  Returns {:ok, binary()} | {:error, any, ...}.
  """
  def predict_filepath_from_metadata(url, info_json_filepath, command_opts \\ [], addl_opts \\ []) do
    action = :predict_filepath_from_metadata
    all_command_opts = [:simulate, :skip_download, load_info_json: info_json_filepath] ++ command_opts
    runner_opts = Keyword.put_new(addl_opts, :skip_sleep_interval, true)

    with {:ok, output} <- backend_runner().run(url, action, all_command_opts, "%(.{filename})j", runner_opts),
         {:ok, parsed_json} <- ResponseDecoder.decode(output, action) do
      {:ok, parsed_json["filename"]}
    end
  end

  @doc """
  Returns the output template for yt-dlp's indexing command.

  NOTE: playlist_index is really only useful for playlists that will never change their order.
  NOTE: I've switched back to `original_url` (from `webpage_url`) since it's started indicating
        if something is a short via the URL again
  """
  def indexing_output_template(source \\ nil, opts \\ [])

  def indexing_output_template(nil, _opts) do
    "%(.{id,title,live_status,original_url,description,aspect_ratio,duration,upload_date,timestamp,playlist_index,filename,availability,channel_id})j"
  end

  def indexing_output_template(source, opts) do
    if Keyword.get(opts, :content_type) in [:videos, :shorts, :streams] ||
         Sources.output_path_template(source, true) == Sources.output_path_template(source) do
      indexing_output_template()
    else
      # Preserve arbitrary yt-dlp fields so mixed playlists can render Shorts paths offline.
      "%()j"
    end
  end

  @doc """
  Normalizes yt-dlp availability values to the values stored by Pinchflat-ngx.

  Unknown, blank, and missing values return `nil`.

  Returns `:public | :unlisted | :subscriber_only | :premium_only | :needs_auth | :private | nil`.
  """
  def normalize_availability(value) when is_atom(value) do
    if value in @availability_values, do: value
  end

  def normalize_availability(value) when is_binary(value) do
    value = String.trim(value)

    Map.get(@availability_aliases, value) ||
      Enum.find(@availability_values, fn known_value -> Atom.to_string(known_value) == value end)
  end

  def normalize_availability(_value), do: nil

  @doc """
  Transforms a response from yt-dlp into a struct. Interprets the response to
  determine if the media is short-form content. Known channel tabs take precedence
  over the URL/metadata heuristic. Their filenames are already rendered correctly.
  Mixed sources render Shorts predictions offline once, with the profile's quality
  options. Streaming callers can defer this using `render_shorts: false`; their
  prediction stays unknown until final processing.

  Returns %Media{}.
  """
  def response_to_struct(response, source \\ nil, opts \\ []) do
    media = %Media{
      media_id: response["id"],
      title: response["title"],
      description: response["description"],
      original_url: response["original_url"],
      livestream: !!response["live_status"] && response["live_status"] != "not_live",
      duration_seconds: response["duration"] && round(response["duration"]),
      short_form_content: indexed_short_form_content(response, Keyword.get(opts, :content_type)),
      uploaded_at: (response["upload_date"] || response["timestamp"]) && parse_uploaded_at(response),
      playlist_index: response["playlist_index"] || 0,
      availability: normalize_availability(response["availability"]),
      channel_id: response["channel_id"],
      predicted_media_filepath: response["filename"]
    }

    correct_shorts_filepath(media, response, source, opts)
  end

  defp correct_shorts_filepath(%Media{short_form_content: true} = media, response, source, opts)
       when not is_nil(source) do
    cond do
      Keyword.get(opts, :content_type) in [:videos, :shorts, :streams] ->
        media

      Sources.output_path_template(source, true) == Sources.output_path_template(source) ->
        media

      not Keyword.get(opts, :render_shorts, true) ->
        %{media | predicted_media_filepath: nil}

      true ->
        render_shorts_filepath(media, response, source)
    end
  end

  defp correct_shorts_filepath(media, _response, _source, _opts), do: media

  defp render_shorts_filepath(media, response, source) do
    source = Repo.preload(source, :media_profile)
    item = %MediaItem{source: source, short_form_content: true, playlist_index: media.playlist_index}

    # The source's scoped config files apply to this offline render exactly as
    # they would to a download, so the predicted Shorts path matches the real one.
    command_opts =
      [output: DownloadOptionBuilder.build_output_path_for(item)] ++
        DownloadOptionBuilder.build_quality_options_for(source) ++
        DownloadOptionBuilder.build_config_file_options_for(source)

    filepath = FilesystemUtils.generate_metadata_tmpfile(:json)

    try do
      result =
        with :ok <- File.write(filepath, Phoenix.json_library().encode!(response)) do
          predict_filepath_from_metadata(media.original_url, filepath, command_opts)
        end

      case result do
        {:ok, predicted} when is_binary(predicted) and predicted != "" ->
          %{media | predicted_media_filepath: predicted}

        error ->
          Logger.warning("Shorts path prediction failed: #{inspect(error)}")
          %{media | predicted_media_filepath: nil}
      end
    after
      File.rm(filepath)
    end
  end

  defp indexed_short_form_content(_response, :shorts), do: true
  defp indexed_short_form_content(_response, tab) when tab in [:videos, :streams], do: false
  defp indexed_short_form_content(response, _tab), do: response["original_url"] && short_form_content?(response)

  defp short_form_content?(response) do
    if String.contains?(response["original_url"], "/shorts/") do
      true
    else
      # Sometimes shorts are returned without /shorts/ in the URL,
      # so we need to do our best to determine if it's a short. This
      # WILL returns false positives, but it's a best-effort approach
      # that should work for most cases. The aspect_ratio check is
      # based on a gut feeling and may need to be tweaked.
      #
      # These don't fail if duration or aspect_ratio are missing
      # due to Elixir's comparison semantics
      response["duration"] <= 180 && response["aspect_ratio"] <= 0.85
    end
  end

  # yt-dlp can report the timestamp as a float (1749033569.0); from_unix needs an integer
  defp parse_uploaded_at(%{"timestamp" => ts} = response) when is_number(ts) do
    case DateTime.from_unix(trunc(ts)) do
      {:ok, datetime} -> datetime
      _ -> MetadataFileHelpers.parse_upload_date(response["upload_date"])
    end
  end

  # This field is needed before inserting into the database, but absence
  # of this field should fail at insert-time rather than here
  defp parse_uploaded_at(%{"upload_date" => nil}), do: nil
  defp parse_uploaded_at(response), do: MetadataFileHelpers.parse_upload_date(response["upload_date"])

  # `post_live` means the broadcast has ended but YouTube is still processing the
  # recording. It is distinct from `is_live`/`is_upcoming` because the download
  # will become possible on its own, so callers may wait instead of giving up.
  defp parse_downloadable_status(response) do
    case response["live_status"] do
      "is_upcoming" -> {:ok, :upcoming}
      "is_live" -> {:ok, {:live, response["release_timestamp"]}}
      "post_live" -> {:ok, :post_live}
      status when status in ["was_live", "not_live"] -> {:ok, :downloadable}
      # This preserves my tenuous support for non-youtube sources.
      nil -> {:ok, :downloadable}
      _ -> {:error, "Unknown live status: #{response["live_status"]}"}
    end
  end

  defp backend_runner do
    # This approach lets us mock the command for testing
    Application.get_env(:pinchflat, :yt_dlp_runner)
  end
end
