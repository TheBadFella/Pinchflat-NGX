defmodule Pinchflat.Downloading.ResolutionUpgradeWorker do
  @moduledoc """
  Re-downloads a source's videos whose downloaded resolution is below what its
  media profile prefers, but only when YouTube now offers a resolution closer
  to the preference. Each candidate's formats are checked again with yt-dlp, so
  videos that finished processing higher resolutions after download are found.
  At the same resolution, a better configured codec can also qualify.

  Videos downloaded before format details were recorded use the info JSON
  stored with them. Videos with neither are skipped.
  """

  use Pinchflat.Media.MediaQuery

  use Oban.Worker,
    queue: :media_fetching,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable, :executing]],
    tags: ["sources", "media_fetching", "show_in_dashboard"]

  require Logger

  alias __MODULE__
  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Downloading.FormatDetails
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Downloading.QualityOptionBuilder
  alias Pinchflat.Media
  alias Pinchflat.Metadata.MetadataFileHelpers
  alias Pinchflat.Repo
  alias Pinchflat.Settings.CodecPreferences
  alias Pinchflat.Sources
  alias Pinchflat.Tasks

  @doc """
  Queues a resolution upgrade check for a source.

  Returns {:ok, %Task{}} | {:error, :duplicate_job} | {:error, %Ecto.Changeset{}}
  """
  def kickoff_with_task(source, opts \\ []) do
    %{id: source.id}
    |> ResolutionUpgradeWorker.new(opts)
    |> Tasks.create_job_with_task(source)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => source_id}}) do
    source = source_id |> Sources.get_source!() |> Repo.preload(:media_profile)

    case target_height(source.media_profile) do
      nil ->
        Logger.info("Source ##{source.id} downloads audio only; no resolution upgrade to check")

      target ->
        {video_pref, audio_pref} = QualityOptionBuilder.codec_preferences(source.media_profile)
        preferences = %{video: CodecPreferences.parse(video_pref), audio: CodecPreferences.parse(audio_pref)}

        queued =
          MediaQuery.new()
          |> where(^MediaQuery.for_source(source))
          |> where(^MediaQuery.downloaded())
          |> Repo.all()
          |> Enum.count(&maybe_upgrade(&1, source, target, preferences))

        Logger.info("Queued #{queued} quality upgrades for source ##{source.id} (target #{target}p)")
    end

    :ok
  rescue
    Ecto.NoResultsError -> :ok
  end

  defp maybe_upgrade(media_item, source, target, preferences) do
    media_item = Repo.preload(media_item, [:metadata, source: :media_profile])
    check_codecs? = preferences.video != [] or preferences.audio != []

    stored =
      if is_nil(media_item.video_height) or
           (check_codecs? and (is_nil(media_item.video_codec) or is_nil(media_item.audio_codec))),
         do: stored_format(media_item),
         else: %{}

    current = %{
      video_height: media_item.video_height || stored[:video_height],
      video_codec: media_item.video_codec || stored[:video_codec],
      audio_codec: media_item.audio_codec || stored[:audio_codec]
    }

    with height when is_integer(height) <- current.video_height,
         true <- height < target or (height == target and check_codecs?),
         {:ok, info} <- fetch_formats(media_item, source) do
      selected = FormatDetails.from_info(info)
      available = Map.take(selected, [:max_available_height, :available_video_codecs])
      Media.update_media_item(media_item, Map.merge(current, available))

      if better_format?(selected, current, target, preferences) do
        Logger.info("Re-downloading media item ##{media_item.id}: a closer quality match is now offered")
        match?({:ok, _}, MediaDownloadWorker.kickoff_with_task(media_item, %{quality_upgrade?: true}))
      else
        false
      end
    else
      _ -> false
    end
  end

  defp better_format?(selected, current, target, preferences) do
    height = selected.video_height

    is_integer(height) and height <= target and
      (height > current.video_height or
         (height == current.video_height and codec_upgrade?(current, selected, preferences)))
  end

  defp codec_upgrade?(current, selected, preferences) do
    comparisons = [
      compare_codec(:video, current.video_codec, selected.video_codec, preferences.video),
      compare_codec(:audio, current.audio_codec, selected.audio_codec, preferences.audio)
    ]

    :better in comparisons and :worse not in comparisons
  end

  defp compare_codec(_kind, _current, _selected, []), do: :unchanged
  defp compare_codec(_kind, nil, _selected, _preferences), do: :unchanged
  defp compare_codec(_kind, _current, nil, _preferences), do: :worse

  defp compare_codec(kind, current, selected, preferences) do
    families = Enum.map(preferences, &CodecPreferences.family(kind, &1))
    current_rank = Enum.find_index(families, &(&1 == CodecPreferences.family(kind, current))) || length(families)
    selected_rank = Enum.find_index(families, &(&1 == CodecPreferences.family(kind, selected))) || length(families)

    cond do
      selected_rank < current_rank -> :better
      selected_rank > current_rank -> :worse
      true -> :unchanged
    end
  end

  defp stored_format(%{metadata: %{metadata_filepath: path}}) when is_binary(path) do
    case File.exists?(path) && MetadataFileHelpers.read_compressed_metadata(path) do
      {:ok, info} -> FormatDetails.from_info(info)
      _ -> %{}
    end
  end

  defp stored_format(_media_item), do: %{}

  defp fetch_formats(media_item, source) do
    template = "%(.{height,vcodec,acodec,formats})j"

    command_opts =
      [:simulate, :skip_download, :no_warnings, :ignore_no_formats_error] ++
        DownloadOptionBuilder.build_youtube_options_for(media_item) ++
        DownloadOptionBuilder.build_quality_options_for(media_item) ++
        DownloadOptionBuilder.build_config_file_options_for(media_item)

    addl_opts = [use_cookies: Sources.use_cookies?(source, :downloading)]

    with :ok <- QualityOptionBuilder.preflight(source.media_profile),
         {:ok, output} <- runner().run(media_item.original_url, :check_formats, command_opts, template, addl_opts),
         {:ok, %{"formats" => formats} = info} when is_list(formats) <- Phoenix.json_library().decode(output) do
      {:ok, info}
    else
      error ->
        Logger.warning("Could not check formats for media item ##{media_item.id}: #{inspect(error)}")
        :error
    end
  end

  defp target_height(%{preferred_resolution: :audio}), do: nil

  defp target_height(%{preferred_resolution: resolution}) do
    {height, _} = resolution |> Atom.to_string() |> Integer.parse()
    height
  end

  defp runner, do: Application.get_env(:pinchflat, :yt_dlp_runner)
end
