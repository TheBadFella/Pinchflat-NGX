defmodule Pinchflat.Media.FileReferences do
  @moduledoc """
  Checks whether a recorded media or source path has another reference.
  """

  import Ecto.Query

  alias Pinchflat.Database
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source

  @doc """
  Returns whether another record still references the path. Pass the item or
  source being operated on so its own reference is excluded.
  """
  def shared?(nil, _opts), do: false

  def shared?(from_path, opts) do
    media_item_id = Keyword.get(opts, :media_item_id)
    source_id = Keyword.get(opts, :source_id)

    path_shared_by_other_media_item?(from_path, media_item_id) or
      path_shared_by_other_source?(from_path, source_id, Keyword.get(opts, :active_sources_only, false))
  end

  @doc """
  Refuses a write when another record still references any destination.
  """
  def ensure_unshared_paths(paths, media_item_id) do
    if Enum.any?(paths, &shared?(&1, media_item_id: media_item_id)),
      do: {:error, :shared_download_path},
      else: :ok
  end

  defp path_shared_by_other_media_item?(from_path, media_item_id) do
    scalar_query =
      from(m in MediaItem,
        where:
          m.media_filepath == ^from_path or
            m.thumbnail_filepath == ^from_path or
            m.metadata_filepath == ^from_path or
            m.nfo_filepath == ^from_path
      )

    scalar_query =
      if media_item_id do
        where(scalar_query, [m], m.id != ^media_item_id)
      else
        scalar_query
      end

    if Repo.exists?(scalar_query) do
      true
    else
      subtitles_query =
        if Database.sqlite?() do
          from(m in MediaItem,
            where:
              fragment(
                "EXISTS (SELECT 1 FROM json_each(?) AS subtitle WHERE json_extract(subtitle.value, '$[1]') = ?)",
                m.subtitle_filepaths,
                ^from_path
              )
          )
        else
          from(m in MediaItem,
            where:
              fragment(
                "EXISTS (SELECT 1 FROM generate_subscripts(?, 1) AS subtitle(idx) WHERE ?[subtitle.idx][2] = ?)",
                m.subtitle_filepaths,
                m.subtitle_filepaths,
                ^from_path
              )
          )
        end

      subtitles_query =
        if media_item_id do
          where(subtitles_query, [m], m.id != ^media_item_id)
        else
          subtitles_query
        end

      Repo.exists?(subtitles_query)
    end
  end

  defp path_shared_by_other_source?(from_path, source_id, active_only?) do
    query =
      from(s in Source,
        where:
          s.poster_filepath == ^from_path or
            s.fanart_filepath == ^from_path or
            s.banner_filepath == ^from_path or
            s.nfo_filepath == ^from_path
      )

    query =
      if source_id do
        where(query, [s], s.id != ^source_id)
      else
        query
      end

    query = if active_only?, do: where(query, [s], is_nil(s.marked_for_deletion_at)), else: query
    Repo.exists?(query)
  end
end
