defmodule Pinchflat.Library.MigrationPreview do
  @moduledoc """
  Reports duplicate YouTube library records and the existing data a migration must preserve.
  """

  import Ecto.Query

  alias Pinchflat.DeletionHistory.DeletionEvent
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.MediaWatch.MediaWatch, as: Watch
  alias Pinchflat.Reconciliation.ReconcilePlanItem
  alias Pinchflat.Repo
  alias Pinchflat.Sources.PlaylistMembership
  alias Pinchflat.Sources.Source
  alias Pinchflat.Tasks.Task

  @youtube_id ~r/\A[A-Za-z0-9_-]{11}\z/
  @channel_id ~r/\AUC[A-Za-z0-9_-]{22}\z/

  @doc """
  Returns one read-only page of migration candidates after a YouTube video ID.

  The next cursor is nil on the last page. Paths are recorded references;
  files are not opened and no record is selected for deletion.
  """
  def report(after_video_id \\ "", limit \\ 100) when is_binary(after_video_id) and limit in 1..250 do
    ids =
      youtube_items()
      |> where([item], item.media_id > ^after_video_id)
      |> group_by([item], item.media_id)
      |> having([item], count(item.id) > 1)
      |> order_by([item], asc: item.media_id)
      |> select([item], item.media_id)
      |> limit(^(limit + 1))
      |> Repo.all()

    {page, lookahead} = Enum.split(ids, limit)

    %{
      groups: if(page == [], do: [], else: describe_groups(page)),
      next_after_video_id: if(lookahead == [], do: nil, else: List.last(page))
    }
  end

  defp youtube_items do
    from item in MediaItem,
      join: source in assoc(item, :source),
      where: source.collection_type in [:channel, :playlist, :video],
      where: not like(source.collection_id, "yt-dlp:%"),
      where: fragment("length(?)", item.media_id) == 11
  end

  defp describe_groups(video_ids) do
    items =
      youtube_items()
      |> where([item], item.media_id in ^video_ids)
      |> order_by([item], asc: item.media_id, asc: item.id)
      |> Repo.all()
      |> Repo.preload([:metadata, source: :media_profile])

    item_ids = Enum.map(items, & &1.id)
    source_ids = items |> Enum.map(& &1.source_id) |> Enum.uniq()

    memberships =
      Repo.all(
        from membership in PlaylistMembership,
          where: membership.media_id in ^video_ids and membership.source_id in ^source_ids,
          order_by: [asc: membership.playlist_id, asc: membership.position, asc: membership.id],
          select:
            {membership.source_id, membership.media_id,
             map(membership, [:playlist_id, :playlist_title, :position, :entry_index])}
      )
      |> Enum.group_by(fn {source_id, media_id, _} -> {source_id, media_id} end, fn {_, _, entry} -> entry end)

    watches =
      Repo.all(
        from watch in Watch,
          where: watch.media_item_id in ^item_ids,
          order_by: [asc: watch.id],
          select:
            {watch.media_item_id,
             map(watch, [:id, :media_item_uuid, :source_uuid, :archive_state, :original_manifest_path, :released_at])}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    references = %{
      tasks: reference_counts(Task, item_ids),
      reconciliation: reference_counts(ReconcilePlanItem, item_ids),
      deletions: reference_counts(DeletionEvent, item_ids)
    }

    items_by_video_id = Enum.group_by(items, & &1.media_id)

    Enum.map(video_ids, fn video_id ->
      records =
        items_by_video_id
        |> Map.get(video_id, [])
        |> Enum.map(&describe_item(&1, watches, memberships, references))

      describe_group(video_id, records)
    end)
  end

  defp describe_item(item, watches, memberships, references) do
    source = item.source
    profile = source.media_profile

    %{
      id: item.id,
      uuid: item.uuid,
      channel_id: channel_id(item),
      source:
        Map.take(source, [
          :id,
          :uuid,
          :collection_type,
          :collection_id,
          :owner_channel_id,
          :custom_name,
          :media_profile_id,
          :enabled,
          :download_media,
          :series_directory,
          :nfo_filepath,
          :poster_filepath,
          :fanart_filepath,
          :banner_filepath
        ]),
      playlist_index: item.playlist_index,
      memberships: Map.get(memberships, {source.id, item.media_id}, []),
      files: Map.take(item, MediaItem.filepath_attributes()),
      stored_metadata: item.metadata && Map.take(item.metadata, [:id, :metadata_filepath, :thumbnail_filepath]),
      media_downloaded_at: item.media_downloaded_at,
      recorded_format: Map.take(item, [:duration_seconds, :video_height, :video_codec, :audio_codec]),
      watch_records: Map.get(watches, item.id, []),
      task_count: Map.get(references.tasks, item.id, 0),
      reconciliation_row_count: Map.get(references.reconciliation, item.id, 0),
      deletion_event_count: Map.get(references.deletions, item.id, 0),
      download_format:
        Map.take(profile, [:preferred_resolution, :media_container, :video_codec_preference, :audio_codec_preference]),
      output_path_template: source.output_path_template_override || profile.output_path_template,
      shorts_output_path_template: source.output_path_template_shorts_override || profile.output_path_template_shorts,
      retention: %{
        period_days: Source.effective_retention_period_days(source),
        keep_newest_count: source.keep_newest_count,
        download_cutoff_date: source.download_cutoff_date,
        download_cutoff_days: source.download_cutoff_days,
        prevent_culling: item.prevent_culling,
        prevent_download: item.prevent_download
      }
    }
  end

  defp channel_id(item) do
    source = item.source

    fallback =
      case source.collection_type do
        :channel -> source.collection_id
        :video -> source.owner_channel_id
        :playlist -> nil
      end

    Enum.find([item.channel_id, fallback], fn id -> is_binary(id) and Regex.match?(@channel_id, id) end)
  end

  defp describe_group(video_id, records) do
    channel_ids = records |> Enum.map(& &1.channel_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()

    paths =
      records |> Enum.map(& &1.files.media_filepath) |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq() |> Enum.sort()

    %{
      provider: :youtube,
      video_id: video_id,
      channel_ids: channel_ids,
      identity: identity_status(video_id, channel_ids),
      recorded_media_paths: paths,
      distinct_media_paths: length(paths),
      retention_differs: length(Enum.uniq_by(records, & &1.retention)) > 1,
      download_format_differs: length(Enum.uniq_by(records, & &1.download_format)) > 1,
      records: records
    }
  end

  defp identity_status(video_id, channel_ids) do
    cond do
      not Regex.match?(@youtube_id, video_id) -> :invalid_video_id
      channel_ids == [] -> :channel_unverified
      length(channel_ids) > 1 -> :conflicting_channels
      true -> :candidate
    end
  end

  defp reference_counts(schema, item_ids) do
    Repo.all(
      from row in schema,
        where: row.media_item_id in ^item_ids,
        group_by: row.media_item_id,
        select: {row.media_item_id, count(row.id)}
    )
    |> Map.new()
  end
end
