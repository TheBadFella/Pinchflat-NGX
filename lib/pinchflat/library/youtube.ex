defmodule Pinchflat.Library.Youtube do
  @moduledoc """
  Resolves YouTube video and uploader identities across acquisition sources.
  """

  import Ecto.Query

  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source

  @video_id ~r/\A[A-Za-z0-9_-]{11}\z/
  @channel_id ~r/\AUC[A-Za-z0-9_-]{22}\z/

  @doc """
  Saves a media record and its library membership in the same transaction.

  Other sites keep their existing acquisition records without a YouTube identity.
  """
  def persist_acquisition(%Ecto.Changeset{} = changeset) do
    if is_nil(changeset.data.id) or Map.has_key?(changeset.changes, :media_id) or
         Map.has_key?(changeset.changes, :source_id) do
      if Repo.in_transaction?() do
        save_acquisition(changeset)
      else
        Repo.transact(fn -> save_acquisition(changeset) end)
      end
    else
      Repo.insert_or_update(changeset)
    end
  end

  @doc """
  Returns a YouTube video's library ID and its existing acquisition record IDs.
  """
  def video(video_id) when is_binary(video_id) do
    Repo.one(
      from video in "library_videos",
        where: video.provider == "youtube" and video.video_id == ^video_id,
        select: %{id: type(video.id, :integer)},
        limit: 1
    )
    |> case do
      nil ->
        nil

      video ->
        acquisition_ids =
          Repo.all(
            from acquisition in "library_video_acquisitions",
              where: acquisition.library_video_id == ^video.id,
              order_by: acquisition.media_item_id,
              select: type(acquisition.media_item_id, :integer)
          )

        Map.merge(video, %{video_id: video_id, acquisition_ids: acquisition_ids})
    end
  end

  @doc """
  Returns whether another acquisition of this YouTube video has a recorded download.
  """
  def downloaded_by_another_acquisition?(%MediaItem{id: media_item_id}) do
    Repo.exists?(
      from current in "library_video_acquisitions",
        join: other in "library_video_acquisitions",
        on: other.library_video_id == current.library_video_id,
        join: item in MediaItem,
        on: item.id == other.media_item_id,
        where: current.media_item_id == type(^media_item_id, :integer),
        where: item.id != ^media_item_id and not is_nil(item.media_filepath)
    )
  end

  @doc false
  def media_query do
    from item in MediaItem,
      join: source in assoc(item, :source),
      where: source.collection_type in [:channel, :playlist, :video],
      where: not like(source.collection_id, "yt-dlp:%"),
      where: fragment("length(?)", item.media_id) == 11
  end

  @doc """
  Returns the uploader ID when the stored acquisitions agree, or nil.

  A playlist owner is never treated as the uploader of its videos.
  """
  def uploader_id(%MediaItem{media_id: video_id, source: %Source{} = source} = item) when is_binary(video_id) do
    if youtube_source?(source) and video_id?(video_id) do
      observations =
        media_query()
        |> where([item], item.media_id == ^video_id)
        |> select(
          [item, source],
          {item.channel_id, source.collection_type, source.collection_id, source.owner_channel_id}
        )
        |> Repo.all()

      current = {item.channel_id, source.collection_type, source.collection_id, source.owner_channel_id}

      case [current | observations] |> Enum.map(&observed_uploader_id/1) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
        [id] -> id
        _ -> nil
      end
    end
  end

  def uploader_id(_item), do: nil

  @doc false
  def observed_uploader_id(%MediaItem{source: source} = item) do
    observed_uploader_id({item.channel_id, source.collection_type, source.collection_id, source.owner_channel_id})
  end

  def observed_uploader_id({channel_id, collection_type, collection_id, owner_channel_id}) do
    fallback =
      case collection_type do
        :channel -> collection_id
        :video -> owner_channel_id
        :playlist -> nil
      end

    Enum.find([channel_id, fallback], &(is_binary(&1) and Regex.match?(@channel_id, &1)))
  end

  @doc false
  def video_id?(value), do: Regex.match?(@video_id, value)

  defp save_acquisition(changeset) do
    with {:ok, item} <- Repo.insert_or_update(changeset, mode: :savepoint) do
      sync_acquisition(item, Repo.get!(Source, item.source_id))
      {:ok, item}
    end
  end

  defp sync_acquisition(item, source) do
    if youtube_source?(source) and video_id?(item.media_id) do
      Repo.insert_all("library_videos", [%{provider: "youtube", video_id: item.media_id}],
        conflict_target: [:provider, :video_id],
        on_conflict: :nothing
      )

      library_id =
        Repo.one!(
          from video in "library_videos",
            where: video.provider == "youtube" and video.video_id == ^item.media_id,
            select: type(video.id, :integer)
        )

      Repo.insert_all(
        "library_video_acquisitions",
        [%{library_video_id: library_id, media_item_id: item.id}],
        conflict_target: [:media_item_id],
        on_conflict: {:replace, [:library_video_id]}
      )
    else
      Repo.delete_all(from acquisition in "library_video_acquisitions", where: acquisition.media_item_id == ^item.id)
    end
  end

  defp youtube_source?(%Source{collection_type: type} = source) do
    type in [:channel, :playlist, :video] and not Source.other_site?(source)
  end
end
