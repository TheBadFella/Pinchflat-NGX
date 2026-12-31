defmodule Pinchflat.FastIndexing.FastIndexingHelpers do
  @moduledoc """
  Methods for performing fast indexing tasks and managing the fast indexing process.

  Many of these methods are made to be kickoff or be consumed by workers.
  """

  require Logger

  use Pinchflat.Media.MediaQuery

  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.Tasks
  alias Pinchflat.Sources
  alias Pinchflat.Sources.Source
  alias Pinchflat.FastIndexing.YoutubeRss
  alias Pinchflat.FastIndexing.YoutubeApi
  alias Pinchflat.Downloading.DownloadingHelpers
  alias Pinchflat.FastIndexing.FastIndexingWorker
  alias Pinchflat.YtDlp.TransientMedia
  alias Pinchflat.YtDlp.MediaCollection
  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Downloading.DownloadError

  alias Pinchflat.YtDlp.Media, as: YtDlpMedia

  @doc """
  Kicks off a new fast indexing task for a source. This will delete any existing fast indexing
  tasks for the source before starting a new one.

  Returns {:ok, %Task{}}
  """
  def kickoff_indexing_task(%Source{} = source) do
    Tasks.delete_pending_tasks_for(source, "FastIndexingWorker", include_executing: true)
    FastIndexingWorker.kickoff_with_task(source)
  end

  @doc """
  Fetches new media IDs for a source from YT's API or RSS, indexes them, and kicks off downloading
  tasks for any pending media items. See comments in `FastIndexingWorker` for more info on the
  order of operations and how this fits into the indexing process.

  Returns [%MediaItem{}] where each item is a new media item that was created _but not necessarily
  downloaded_.
  """
  def index_and_kickoff_downloads(%Source{} = source) do
    {items, _pending} = index_and_kickoff_downloads(source, %{})
    items
  end

  @doc false
  def index_and_kickoff_downloads(%Source{} = source, pending) do
    # The media_profile is needed to determine the quality options to _then_ determine a more
    # accurate predicted filepath
    source = Repo.preload(source, [:media_profile])

    {:ok, media_ids} = get_recent_media_ids(source)
    existing_media_items = list_media_items_by_media_id_for(source, media_ids)
    new_media_ids = media_ids -- Enum.map(existing_media_items, & &1.media_id)

    # Do not fetch translated titles just for a deferred broadcast.
    {new_media_ids, waiting} = due_ids(new_media_ids, pending, System.system_time(:second))

    translated_titles =
      if new_media_ids == [],
        do: %{},
        else: MediaCollection.get_source_translated_titles(source, [source.original_url], playlist_end: 30)

    {maybe_new_media_items, pending} =
      Enum.map_reduce(new_media_ids, waiting, fn media_id, acc ->
        result = create_media_item_from_media_id(source, media_id, translated_titles)

        case index_result(result) do
          {:defer, seconds} ->
            deadline = System.system_time(:second) + seconds
            Logger.info("Skipping transient live event #{media_id} for #{seconds}s")
            {nil, Map.put(acc, media_id, deadline)}

          {:ok, media_item} ->
            DownloadingHelpers.kickoff_download_if_pending(media_item, priority: 0)
            {media_item, acc}

          {:skipped, :before_index_cutoff} ->
            {nil, acc}

          {:error, message, _status} = err ->
            if TransientMedia.error?(message) do
              Logger.info("Skipping transient live event '#{media_id}': #{inspect(message)}")
              {nil, acc}
            else
              Logger.error("Error creating media item '#{media_id}' from URL: #{inspect(err)}")
              {nil, acc}
            end

          err ->
            Logger.error("Error creating media item '#{media_id}' from URL: #{inspect(err)}")
            {nil, acc}
        end
      end)

    # Pick up any stragglers. Intentionally has a lower priority than the per-media item
    # kickoff above
    DownloadingHelpers.enqueue_pending_download_tasks(source, priority: 1)

    {Enum.filter(maybe_new_media_items, & &1), pending}
  end

  # Keep only current, unindexed IDs. A due ID gets a fresh lookup, so a
  # rescheduled event can supply a new countdown without blocking other items.
  @doc false
  def due_ids(ids, pending, now) do
    waiting =
      pending
      |> Map.take(ids)
      |> Map.filter(fn {_, deadline} -> is_integer(deadline) and deadline > now and deadline <= now + 86_400 end)

    {Enum.reject(ids, &Map.has_key?(waiting, &1)), waiting}
  end

  defp index_result({:error, message, _} = result), do: countdown(message, result)
  defp index_result({:error, message} = result), do: countdown(message, result)
  defp index_result(result), do: result

  defp countdown(message, result) do
    case TransientMedia.upcoming_delay(message) do
      nil -> result
      seconds -> {:defer, seconds}
    end
  end

  # If possible, use the YouTube API to fetch media IDs. If that fails, fall back to the RSS feed.
  # If the YouTube API isn't set up, just use the RSS feed.
  defp get_recent_media_ids(source) do
    with true <- YoutubeApi.enabled?(),
         {:ok, media_ids} <- YoutubeApi.get_recent_media_ids(source) do
      {:ok, media_ids}
    else
      _ -> YoutubeRss.get_recent_media_ids(source)
    end
  end

  defp list_media_items_by_media_id_for(source, media_ids) do
    MediaQuery.new()
    |> where(^dynamic([mi], ^MediaQuery.for_source(source) and mi.media_id in ^media_ids))
    |> Repo.all()
  end

  defp create_media_item_from_media_id(source, media_id, translated_titles) do
    url = "https://www.youtube.com/watch?v=#{media_id}"

    command_opts =
      [output: DownloadOptionBuilder.build_output_path_for(source)] ++
        DownloadOptionBuilder.build_quality_options_for(source) ++
        DownloadOptionBuilder.build_youtube_options_for(source)

    case fetch_media_attributes(source, url, command_opts) do
      {:ok, media_attrs} ->
        if Source.before_index_cutoff?(source, media_attrs.uploaded_at) do
          Logger.info(
            "Skipping media '#{media_id}' published at #{media_attrs.uploaded_at} before index cutoff #{source.index_cutoff_date}"
          )

          {:skipped, :before_index_cutoff}
        else
          translated_title = MediaCollection.translated_title_for(media_attrs, translated_titles)
          Media.create_media_item_from_backend_attrs(source, media_attrs, translated_title)
        end

      err ->
        err
    end
  end

  defp fetch_media_attributes(source, url, command_opts) do
    # Fast indexing discovers IDs first; fetching each video's details is a metadata operation.
    use_cookies = Sources.use_cookies?(source, :metadata)

    result =
      Sources.with_cookie_options(source, :metadata, [base_opts: [source: source]], fn addl_opts ->
        YtDlpMedia.get_media_attributes(url, command_opts, addl_opts)
      end)

    case result do
      {:error, message, _status} when not use_cookies ->
        if Sources.use_cookies?(source, :error_recovery) and
             source.player_client not in Source.cookie_incompatible_player_clients() and
             DownloadError.cookie_recoverable?(message) do
          YtDlpMedia.get_media_attributes(url, command_opts, use_cookies: true, source: source)
        else
          result
        end

      _ ->
        result
    end
  end
end
