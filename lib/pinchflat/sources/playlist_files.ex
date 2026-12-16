defmodule Pinchflat.Sources.PlaylistFiles do
  @moduledoc """
  Writes `.m3u` playlist files for channel and playlist sources with
  `playlist_files` on, listing downloaded videos in playlist order.

  Channel sources write one file per YouTube playlist on the channel, so media
  servers and players can show playlists including videos in more than one
  playlist. Playlist sources write one file named after the playlist's
  `collection_name`.

  Channel playlist files prefer the fixed output folder when it contains all
  the downloads. Playlist sources use the deepest common download folder.
  Entries use relative paths. Each file carries a `#PINCHFLAT-NGX-SOURCE:<id>` line;
  only files with this source's line (or files whose source no longer exists
  when writing a replacement) are replaced or removed, so playlist files
  written by people or other existing sources are left alone.
  """

  import Ecto.Query, warn: false

  require Logger

  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Downloading.OutputPathBuilder
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Repo
  alias Pinchflat.Sources.PlaylistMembership
  alias Pinchflat.Sources.Source
  alias Pinchflat.Utils.FilesystemUtils

  @doc """
  Writes, updates or removes the source's playlist files to match its stored
  playlist memberships and downloaded files. With `playlist_files` off, or when
  no downloaded files remain, the source's earlier playlist files are removed.

  Returns {:ok, written_count} | {:error, reason}
  """
  def sync(source, opts \\ [])

  def sync(%Source{collection_type: type} = source, opts) when type in [:channel, :playlist] do
    stored = stored_media_paths(source)
    downloaded = Enum.filter(stored, &File.regular?/1)
    previous_directory = Keyword.get(opts, :previous_directory)

    directory = directory_for(source, downloaded) || if(downloaded == [], do: previous_directory)

    case directory do
      nil ->
        if type == :playlist, do: remove_previous_playlist_files(source, nil, previous_directory, stored)
        {:ok, 0}

      directory ->
        playlists =
          if source.playlist_files and downloaded != [],
            do: playlists(source, MapSet.new(downloaded)),
            else: []

        written = Enum.flat_map(playlists, &write_playlist(source, directory, &1))
        remove_stale(source, directory, written)

        if type == :playlist and (playlists == [] or written != []) do
          remove_previous_playlist_files(source, directory, previous_directory, stored)
        end

        {:ok, length(written)}
    end
  rescue
    error in [File.Error] ->
      Logger.warning("Could not write playlist files for source ##{source.id}: #{Exception.message(error)}")
      {:error, :file_error}
  end

  def sync(_source, _opts), do: {:ok, 0}

  @doc """
  Returns the directory where `source`'s playlist files belong, or `nil` when no
  directory can be resolved without using the media root itself.
  """
  def directory_for(source, downloaded \\ nil)

  def directory_for(%Source{collection_type: type} = source, downloaded) when type in [:channel, :playlist] do
    paths = downloaded || downloaded_paths(source)
    candidate_paths = if paths == [], do: stored_media_paths(source), else: paths
    media_root = Application.fetch_env!(:pinchflat, :media_directory)
    template_dir = source_template_directory(source)

    case common_directory(candidate_paths) do
      nil -> fallback_directory(source, template_dir, media_root)
      common when type == :playlist -> if common != media_root, do: common
      common -> choose_channel_directory(common, template_dir, media_root)
    end
  end

  def directory_for(_source, _downloaded), do: nil

  @doc """
  Removes this source's marked `.m3u` files from `directory`, leaving
  hand-written files and other sources' files intact.
  """
  def delete_marked_files(%Source{collection_type: type} = source, directory)
      when type in [:channel, :playlist] and is_binary(directory) do
    directory
    |> Path.join("*.m3u")
    |> Path.wildcard()
    |> Enum.filter(&ours?(source, &1))
    |> Enum.each(&FilesystemUtils.delete_file_and_remove_empty_directories/1)
  end

  def delete_marked_files(_source, _directory), do: :ok

  @doc """
  Returns the marker line that identifies a source's playlist files.
  """
  def marker(%Source{id: id}), do: "#PINCHFLAT-NGX-SOURCE:#{id}"

  defp playlists(%Source{collection_type: :channel} = source, downloaded) do
    selected = MapSet.new(source.excluded_playlist_ids || [])
    include_only? = source.playlist_filter_mode == :include

    from(m in PlaylistMembership,
      join: mi in MediaItem,
      on: mi.source_id == m.source_id and mi.media_id == m.media_id,
      where: m.source_id == ^source.id and not is_nil(mi.media_filepath),
      order_by: [asc: m.position, asc: m.entry_index],
      select: {m.playlist_id, m.playlist_title, mi.media_filepath, mi.title, mi.duration_seconds}
    )
    |> Repo.all()
    |> Enum.filter(fn {playlist_id, _title, path, _item_title, _duration} ->
      MapSet.member?(selected, playlist_id) == include_only? and MapSet.member?(downloaded, path)
    end)
    |> Enum.chunk_by(&elem(&1, 0))
    |> uniquely_named()
  end

  defp playlists(%Source{collection_type: :playlist} = source, downloaded) do
    entries =
      from(mi in MediaItem,
        where: mi.source_id == ^source.id and not is_nil(mi.media_filepath),
        order_by: [asc: mi.playlist_index, asc: mi.uploaded_at, asc: mi.id],
        select: {mi.media_filepath, mi.title, mi.duration_seconds}
      )
      |> Repo.all()
      |> Enum.filter(fn {path, _title, _duration} -> MapSet.member?(downloaded, path) end)

    case entries do
      [] ->
        []

      entries ->
        title = playlist_title(source)
        [%{title: title, filename: file_title(title) <> ".m3u", entries: entries}]
    end
  end

  defp playlist_title(source) do
    [source.collection_name, source.custom_name, source.collection_id]
    |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
    |> Kernel.||("Playlist #{source.id}")
  end

  # Two playlists with the same title get their IDs appended so neither file is overwritten.
  defp uniquely_named(playlists) do
    duplicate_titles =
      playlists
      |> Enum.frequencies_by(fn [{_id, title, _, _, _} | _] -> file_title(title) end)
      |> Enum.filter(fn {_title, count} -> count > 1 end)
      |> MapSet.new(&elem(&1, 0))

    Enum.map(playlists, fn [{id, title, _, _, _} | _] = entries ->
      name = file_title(title)
      name = if MapSet.member?(duplicate_titles, name), do: "#{name} (#{file_title(id)})", else: name
      normalized = Enum.map(entries, fn {_id, _title, path, item_title, duration} -> {path, item_title, duration} end)
      %{title: title, filename: name <> ".m3u", entries: normalized}
    end)
  end

  defp write_playlist(source, directory, playlist) do
    path = Path.join(directory, playlist.filename)
    contents = render(source, directory, playlist)

    cond do
      File.exists?(path) and not replaceable?(source, path) ->
        Logger.warning("Not replacing #{path}: it was not written for source ##{source.id}")
        []

      File.exists?(path) and File.read!(path) == contents ->
        [path]

      true ->
        File.write!(path, contents)
        [path]
    end
  end

  defp render(source, directory, playlist) do
    lines =
      Enum.flat_map(playlist.entries, fn {media_path, item_title, duration} ->
        ["#EXTINF:#{duration || -1},#{one_line(item_title)}", Path.relative_to(media_path, directory)]
      end)

    Enum.join(["#EXTM3U", "#PLAYLIST:#{one_line(playlist.title)}", marker(source) | lines], "\n") <> "\n"
  end

  defp remove_stale(source, directory, written) do
    keep = MapSet.new(written)

    directory
    |> Path.join("*.m3u")
    |> Path.wildcard()
    |> Enum.reject(&MapSet.member?(keep, &1))
    |> Enum.filter(&ours?(source, &1))
    |> Enum.each(&File.rm/1)
  end

  # The previous common folder can be any ancestor of a download. The fixed
  # folder also covers files written by versions that preferred that folder.
  defp remove_previous_playlist_files(source, directory, previous_directory, stored_paths) do
    media_root = Application.fetch_env!(:pinchflat, :media_directory)

    stored_paths
    |> Enum.map(&Path.dirname/1)
    |> Enum.uniq()
    |> Enum.flat_map(&download_directories(&1, media_root))
    |> Enum.concat([source_template_directory(source), previous_directory])
    |> Enum.uniq()
    |> Enum.reject(&(&1 in [nil, directory, media_root]))
    |> Enum.each(&remove_stale(source, &1, []))
  end

  defp download_directories(directory, media_root) do
    if String.starts_with?(directory, media_root <> "/") do
      [directory | download_directories(Path.dirname(directory), media_root)]
    else
      []
    end
  end

  defp replaceable?(%Source{id: source_id}, path) when is_integer(source_id) do
    case read_marker_source_id(path) do
      nil -> false
      ^source_id -> true
      other_id -> not Repo.exists?(from s in Source, where: s.id == ^other_id)
    end
  end

  defp replaceable?(_source, _path), do: false

  defp ours?(%Source{id: source_id}, path) when is_integer(source_id), do: read_marker_source_id(path) == source_id
  defp ours?(_source, _path), do: false

  defp read_marker_source_id(path) do
    case File.read(path) do
      {:ok, contents} ->
        case Regex.run(~r/(?:\A|\r?\n)#PINCHFLAT-NGX-SOURCE:([0-9]+)(?:\r?\n|\z)/, contents) do
          [_, id] -> String.to_integer(id)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp downloaded_paths(source) do
    source
    |> stored_media_paths()
    |> Enum.filter(&File.regular?/1)
  end

  defp stored_media_paths(source) do
    from(mi in MediaItem,
      where: mi.source_id == ^source.id and not is_nil(mi.media_filepath),
      select: mi.media_filepath
    )
    |> Repo.all()
  end

  defp source_template_directory(source) do
    source
    |> Repo.preload(:media_profile)
    |> DownloadOptionBuilder.build_output_path_for(source_template_options(source))
    |> OutputPathBuilder.static_directory()
  end

  defp fallback_directory(source, template_dir, media_root) do
    cond do
      template_dir != media_root ->
        template_dir

      is_binary(source.series_directory) and source.series_directory != media_root ->
        source.series_directory

      true ->
        nil
    end
  end

  defp choose_channel_directory(common, template_dir, media_root) do
    cond do
      template_dir != media_root and (common == template_dir || String.starts_with?(common, template_dir <> "/")) ->
        template_dir

      common != media_root ->
        common

      true ->
        nil
    end
  end

  defp source_template_options(source) do
    %{
      # Prevent per-video placeholders in DownloadOptionBuilder.output_options_map/1
      # from expanding to static text when called with a bare %Source{}.
      "media_item_id" => "%(media_item_id)S",
      "translated_title" => "%(translated_title)S",
      "media_playlist_index" => "%(media_playlist_index)S",
      "media_upload_date_index" => "%(media_upload_date_index)S"
    }
    |> source_collection_options(source)
  end

  defp source_collection_options(options, %Source{collection_type: :channel} = source) do
    options
    |> maybe_put_literal("channel", source.collection_name)
    |> maybe_put_literal("channel_id", source.collection_id)
    |> maybe_put_literal("playlist_channel", source.collection_name)
    |> maybe_put_literal("playlist_channel_id", source.collection_id)
  end

  defp source_collection_options(options, %Source{collection_type: :playlist} = source) do
    options
    |> maybe_put_literal("playlist_title", source.collection_name)
    |> maybe_put_literal("playlist_id", source.collection_id)
  end

  defp maybe_put_literal(map, key, value) when is_binary(value) and value != "" do
    Map.put(map, key, OutputPathBuilder.literal_component(value))
  end

  defp maybe_put_literal(map, _key, _value), do: map

  defp common_directory([]), do: nil

  defp common_directory(paths) do
    paths
    |> Enum.map(&(&1 |> Path.dirname() |> Path.split()))
    |> Enum.reduce(fn parts, common ->
      common |> Enum.zip(parts) |> Enum.take_while(fn {a, b} -> a == b end) |> Enum.map(&elem(&1, 0))
    end)
    |> case do
      [] -> nil
      parts -> Path.join(parts)
    end
  end

  defp file_title(title) do
    {:literal, name} = OutputPathBuilder.literal_component(title)
    String.replace(name, "%%", "%")
  end

  defp one_line(text), do: (text || "") |> String.replace(~r/[\r\n]+/, " ") |> String.trim()
end
