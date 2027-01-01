defmodule Pinchflat.Media do
  @moduledoc """
  The Media context.
  """

  import Ecto.Query, warn: false
  require Logger
  use Pinchflat.Media.MediaQuery

  alias Pinchflat.DeletionHistory
  alias Pinchflat.Downloading.FirstArtifact
  alias Pinchflat.Library.Youtube
  alias Pinchflat.Repo
  alias Pinchflat.Tasks
  alias Pinchflat.Sources.AvailabilityPolicy
  alias Pinchflat.Sources.PlaylistFiles
  alias Pinchflat.Sources.Source
  alias Pinchflat.Media.DownloadState
  alias Pinchflat.Database
  alias Pinchflat.Media.FileReferences
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.MediaWatch
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.Metadata.MediaMetadata

  alias Pinchflat.Lifecycle.UserScripts.CommandRunner, as: UserScriptRunner
  alias Pinchflat.Settings.PendingMediaItemOptions
  alias Pinchflat.Settings.ScopedYtDlpOptions

  # Some fields should only be set on insert and not on update.
  @fields_to_drop_on_update [:playlist_index]

  @doc """
  Returns the list of media_items.

  Returns [%MediaItem{}, ...].
  """
  def list_media_items do
    Repo.all(MediaItem)
  end

  @doc """
  Returns mutually exclusive media statistics for a source.

  The direct-status aggregate applies this precedence to legacy rows that match
  more than one predicate: downloaded, unavailable or removed, failed,
  prevented, then skipped. A second aggregate counts only policy-eligible
  pending rows after excluding those higher-precedence statuses. The skipped
  bucket is then split into pending and unavailable/skipped, so the five
  returned counts cover every media item without one query per status.

  Returns a map with `:downloaded`, `:pending`, `:failed`, `:prevented`, and
  `:unavailable` counts.
  """
  def source_media_statistics(%Source{} = source) do
    direct_counts = source_media_direct_status_counts(source)

    pending_count =
      MediaQuery.new()
      |> MediaQuery.require_assoc(:media_profile)
      |> where(
        ^dynamic(
          [mi, _source, _media_profile],
          # Keep nullable failure fields explicit: SQL `NOT` over a NULL
          # comparison is NULL and would otherwise hide healthy pending rows.
          ^MediaQuery.for_source(source) and
            ^MediaQuery.pending() and
            is_nil(mi.unavailable_at) and
            is_nil(mi.culled_at) and
            is_nil(mi.last_error) and
            (is_nil(mi.error_type) or mi.error_type != :permanent)
        )
      )
      |> Repo.aggregate(:count, :id)

    skipped_count = Map.get(direct_counts, :skipped, 0)

    %{
      downloaded: Map.get(direct_counts, :downloaded, 0),
      pending: pending_count,
      failed: Map.get(direct_counts, :failed, 0),
      prevented: Map.get(direct_counts, :prevented, 0),
      unavailable: max(skipped_count - pending_count, 0) + Map.get(direct_counts, :unavailable, 0)
    }
  end

  @doc """
  Preloads associations used by API serialization.

  Returns [%MediaItem{}, ...] | %MediaItem{}.
  """
  def preload_api_assocs(media_items) do
    Repo.preload(media_items, source: :media_profile)
  end

  @doc """
  Returns a list of media_items that are upgradeable based on the redownload delay
  of the media_profile their source belongs to. In this context, upgradeable means
  that it's been long enough since upload that the video may be in a higher quality
  or have better sponsorblock segments (or similar).

  The logic is that a media_item is past_redownload_delay if the media_item's uploaded_at is
  at least redownload_delay_days ago AND `media_downloaded_at` - `redownload_delay_days`
  is before the media_item's `uploaded_at`.

  This logic grabs media that we've recently downloaded AND is recently uploaded, but
  doesn't grab media that we've recently downloaded and was uploaded a long time ago.
  This also makes things work as expected when downloading media from a source for the
  first time.

  Excludes media eligible for retention deletion. Media protected from deletion
  remains eligible for upgrades.

  Returns [%MediaItem{}, ...]
  """
  def list_upgradeable_media_items do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^MediaQuery.upgradeable())
    |> Repo.all()
  end

  @doc """
  Returns up to `limit` media items due for a one-time automatic quality check,
  ordered oldest download first.
  """
  def list_quality_check_due_media_items(limit \\ 50) do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^MediaQuery.due_for_quality_check())
    |> order_by([mi], asc: mi.media_downloaded_at)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc """
  Returns true if the given media item id is still due for a one-time automatic
  quality check.
  """
  def quality_check_due?(media_item_id) do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where([mi], mi.id == ^media_item_id)
    |> where(^MediaQuery.due_for_quality_check())
    |> Repo.exists?()
  end

  @doc """
  Returns a list of pending media_items for a given source, where
  pending means the media_item satisfies `MediaQuery.pending`. You
  should really check out that function if you need to know more
  because it has a lot going on.

  Returns [%MediaItem{}, ...].
  """
  def list_pending_media_items_for(%Source{} = source) do
    source
    |> pending_media_items_query()
    |> Repo.all()
  end

  @doc """
  Counts the media items Download Pending would queue for a source.

  Returns integer()
  """
  def count_pending_media_items_for(%Source{} = source) do
    source
    |> pending_media_items_query()
    |> exclude(:order_by)
    |> Repo.aggregate(:count, :id)
  end

  @doc """
  Returns pending media items for a given source with only `:id` and `:uploaded_at` loaded from the
  database, for callers that only need to enqueue work.

  Every other field is its schema default rather than the stored value, so these
  structs must not be used for display or download decisions. Use
  `list_pending_media_items_for/1` when full rows are needed.

  Returns [%MediaItem{}, ...].
  """
  def list_pending_media_items_for_enqueue(%Source{} = source) do
    source
    |> pending_media_items_query()
    |> select([mi], struct(mi, [:id, :uploaded_at]))
    |> Repo.all()
  end

  @doc """
  Returns pending media items that have a recorded download error.

  Returns [%MediaItem{}, ...]
  """
  def list_failed_media_items do
    failed_media_query()
    |> Repo.all()
  end

  @doc """
  Returns pending media items for a source that have a recorded download error.

  Returns [%MediaItem{}, ...]
  """
  def list_failed_media_items_for(%Source{} = source) do
    failed_media_query()
    |> where(^dynamic(^MediaQuery.for_source(source)))
    |> Repo.all()
  end

  @doc """
  For a given media_item, tells you if it is pending download. This is defined as
  the media_item satisfying `MediaQuery.pending` which you should really check out.

  Intentionally does not take the `download_media` setting of the source into account.

  Returns boolean()
  """
  def pending_download?(%MediaItem{} = media_item) do
    media_item = Repo.preload(media_item, source: :media_profile)

    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic([m, s, mp], m.id == ^media_item.id and ^MediaQuery.pending()))
    |> Repo.exists?()
  end

  @doc """
  Checks the current database state to determine whether a media item is eligible
  for retention deletion. Respects the source's retention period and the item's
  deletion protection. A null source period inherits its profile's period.

  Returns boolean()
  """
  def retention_cullable?(%MediaItem{id: id}) do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where([mi], mi.id == ^id)
    |> where(^MediaQuery.cullable())
    |> Repo.exists?()
  end

  @doc """
  Returns a list of media_items that match the search term. Adds a `matching_search_term`
  virtual field to the result set.

  Has explit handling for blank search terms because SQLite doesn't like empty MATCH clauses.

  Returns [%MediaItem{}, ...].
  """
  def search(_search_term, _opts \\ [])
  def search("", _opts), do: []
  def search(nil, _opts), do: []

  def search(search_term, opts) do
    limit = Keyword.get(opts, :limit, 50)

    items =
      MediaQuery.new()
      |> MediaQuery.matching_search_term(search_term)
      |> Repo.maybe_limit(limit)
      |> Repo.all()

    if Keyword.get(opts, :include_source_names, false) and is_integer(limit) and length(items) < limit do
      items ++ search_by_source_name(search_term, limit - length(items), Enum.map(items, & &1.id))
    else
      items
    end
    |> preload_api_assocs()
  end

  defp search_by_source_name(term, limit, excluded_ids) do
    pattern = Pinchflat.Utils.StringUtils.contains_like_pattern(term)

    if pattern do
      MediaQuery.new()
      |> join(:inner, [mi], source in assoc(mi, :source))
      |> where([mi, source], mi.id not in ^excluded_ids)
      |> where(
        [mi, source],
        fragment("lower(?) LIKE ? ESCAPE '\\'", source.custom_name, ^pattern) or
          fragment("lower(?) LIKE ? ESCAPE '\\'", source.collection_name, ^pattern)
      )
      |> order_by([mi], desc: mi.uploaded_at, desc: mi.id)
      |> Repo.maybe_limit(limit)
      |> Repo.all()
    else
      []
    end
  end

  @doc """
  Gets a single media_item.

  Returns %MediaItem{}. Raises `Ecto.NoResultsError` if the Media item does not exist.
  """
  def get_media_item!(id), do: Repo.get!(MediaItem, id)

  @doc """
  Creates a media_item.

  Returns {:ok, %MediaItem{}} | {:error, %Ecto.Changeset{}}
  """
  def create_media_item(attrs) do
    %MediaItem{}
    |> MediaItem.changeset(attrs)
    |> Youtube.persist_acquisition()
  end

  @doc """
  Creates a media item from the attributes returned by the video backend
  (read: yt-dlp).

  Unlike `create_media_item`, this will attempt an update if the media_item
  already exists. This is so that future indexing can pick up attributes that
  we may not have asked for in the past (eg: uploaded_at)

  Returns {:ok, %MediaItem{}} | {:error, %Ecto.Changeset{}}
  """
  def create_media_item_from_backend_attrs(source, media_attrs_struct, translated_title \\ nil) do
    attrs =
      %{source_id: source.id}
      |> Map.merge(Map.from_struct(media_attrs_struct))
      |> maybe_put_translated_title(translated_title)

    result =
      case attrs.media_id do
        nil ->
          insert_media_item_from_backend_attrs(source, attrs)

        media_id ->
          case Repo.get_by(MediaItem, source_id: source.id, media_id: media_id) do
            %MediaItem{} = media_item ->
              update_media_item_from_backend_attrs(media_item, attrs)

            nil ->
              insert_media_item_from_backend_attrs(source, attrs)
          end
      end

    reconcile_availability_policy(source, result)
  end

  @doc """
  Applies the source policy to a newly indexed or rescanned media item.

  Policy transitions preserve manual and error prevention reasons. Blocked
  items have queued work removed, while allowed items only clear a stale policy
  block.
  """
  def reconcile_availability_policy(%Source{} = source, {:ok, %MediaItem{} = media_item}) do
    reconcile_availability_policy(source, media_item)
  end

  def reconcile_availability_policy(%Source{} = source, %MediaItem{} = media_item) do
    allowed? = AvailabilityPolicy.allowed?(source, media_item.availability)
    transition = if allowed?, do: :policy_allowed, else: :policy_block
    result = update_download_state(media_item, transition)

    unless allowed? do
      Tasks.delete_pending_tasks_for(media_item)
    end

    result
  end

  def reconcile_availability_policy(_source, result), do: result

  @doc """
  Applies a pure download-state transition and persists the resulting changes.

  Returns `{:ok, %MediaItem{}} | {:error, %Ecto.Changeset{}}`.
  """
  def update_download_state(%MediaItem{} = media_item, transition) do
    media_item
    |> DownloadState.transition(transition)
    |> then(&update_media_item(media_item, &1))
  end

  @doc """
  Updates a media_item.

  Returns {:ok, %MediaItem{}} | {:error, %Ecto.Changeset{}}
  """
  def update_media_item(%MediaItem{} = media_item, attrs) do
    update_attrs =
      attrs
      |> Map.drop(@fields_to_drop_on_update)
      |> preserve_known_availability(media_item)

    media_item
    |> MediaItem.changeset(update_attrs)
    |> Youtube.persist_acquisition()
  end

  @doc """
  Updates a media_item and its scoped yt-dlp options in one transaction. A file
  failure rolls back the media item update.

  Returns {:ok, %MediaItem{}} | {:error, %Ecto.Changeset{}} |
  {:error, %Ecto.Changeset{}, reason}
  """
  def update_media_item_with_yt_dlp_options(%MediaItem{} = media_item, attrs, opts \\ []) do
    payload = ScopedYtDlpOptions.payload(opts)

    if payload == :absent do
      update_media_item(media_item, attrs)
    else
      expected = ScopedYtDlpOptions.expected_version(opts, :any)
      prior = ScopedYtDlpOptions.prior(:media_item, media_item.id)

      result =
        Repo.transaction(fn ->
          case update_media_item(media_item, attrs) do
            {:ok, updated} ->
              case ScopedYtDlpOptions.save(payload, :media_item, updated.id, expected) do
                :ok ->
                  :ok = PendingMediaItemOptions.supersede_for_item(updated)
                  updated

                {:error, reason} ->
                  Repo.rollback({:yt_dlp_options, reason})
              end

            {:error, changeset} ->
              Repo.rollback({:changeset, changeset})
          end
        end)

      case result do
        {:ok, updated} ->
          {:ok, updated}

        {:error, {:changeset, changeset}} ->
          {:error, changeset}

        {:error, {:yt_dlp_options, reason}} ->
          ScopedYtDlpOptions.restore(:media_item, media_item.id, prior, payload)
          {:error, %{change_media_item(media_item, attrs) | action: :update}, reason}

        {:error, reason} ->
          ScopedYtDlpOptions.restore(:media_item, media_item.id, prior, payload)
          {:error, %{change_media_item(media_item, attrs) | action: :update}, reason}
      end
    end
  end

  @doc """
  Deletes a media_item, its associated tasks, and our internal metadata files.
  Can optionally delete the media_item's media files (media, thumbnail, subtitles, etc).

  Returns {:ok, %MediaItem{}} | {:error, %Ecto.Changeset{}}
  """
  def delete_media_item(%MediaItem{} = media_item, opts \\ []) do
    delete_files = Keyword.get(opts, :delete_files, false)

    result =
      with_file_deletion_fence(media_item, fn media_item ->
        with :ok <- maybe_protect_watched_record(media_item),
             :ok <- maybe_protect_watched_active_files(media_item, delete_files),
             {:ok, _} <- if(delete_files, do: do_delete_media_files(media_item), else: {:ok, 0}),
             :ok <- delete_internal_metadata_files(media_item) do
          Tasks.delete_tasks_for(media_item)
          Repo.delete(media_item)
        end
      end)

    if match?({:ok, _}, result) and delete_files do
      run_user_script(:media_deleted, media_item)
      maybe_sync_playlist_files(media_item)
    end

    result
  end

  @doc """
  Deletes the tasks and media files associated with a media_item but leaves the
  media_item in the database. Does not delete anything to do with associated metadata.

  Optionally accepts a second argument `addl_attrs` which will be merged into the
  media_item before it is updated. Useful for setting things like `prevent_download`
  and `culled_at`, if wanted

  The deletion is recorded in the deletion history with `opts[:reason]`
  (default `:user`).

  Returns {:ok, %MediaItem{}} | {:error, %Ecto.Changeset{}}
  """
  def delete_media_files(%MediaItem{} = media_item, addl_attrs \\ %{}, opts \\ []) do
    filepath_attrs = MediaItem.filepath_attribute_defaults()
    reason = Keyword.get(opts, :reason, :user)
    addl_attrs = maybe_add_manual_prevention_reason(media_item, addl_attrs)

    result =
      with_file_deletion_fence(media_item, fn media_item ->
        with :ok <- allow_file_deletion(media_item, reason),
             :ok <- maybe_protect_watched_active_files(media_item, true),
             {:ok, removed} <- do_delete_media_files(media_item),
             {:ok, updated} <- update_media_item(media_item, Map.merge(filepath_attrs, addl_attrs)) do
          Tasks.delete_tasks_for(media_item)
          {:ok, {updated, removed}}
        end
      end)

    case result do
      {:ok, {updated, removed}} ->
        DeletionHistory.record_media_files_deletion(media_item, reason, removed)
        run_user_script(:media_deleted, media_item)
        maybe_sync_playlist_files(media_item)
        {:ok, updated}

      error ->
        error
    end
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking media_item changes.
  """
  def change_media_item(%MediaItem{} = media_item, attrs \\ %{}) do
    MediaItem.changeset(media_item, attrs)
  end

  @doc """
  Returns media items for a source ordered for manual playlist selection.
  """
  def list_media_items_for_selection(%Source{} = source) do
    MediaQuery.new()
    |> where(^MediaQuery.for_source(source))
    |> order_by([m], asc: m.playlist_index, asc: m.uploaded_at, asc: m.id)
    |> Repo.all()
  end

  @doc """
  Returns pending media items for a source, restricted to a given set of IDs.
  """
  def list_pending_media_items_for_ids(%Source{} = source, media_item_ids) do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(
      ^dynamic(
        [m, s, mp],
        ^MediaQuery.for_source(source) and
          m.id in ^media_item_ids and
          ^MediaQuery.pending()
      )
    )
    |> Repo.all()
  end

  defp failed_media_query do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic(^MediaQuery.download_failed()))
  end

  defp pending_media_items_query(%Source{} = source) do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic(^MediaQuery.for_source(source) and ^MediaQuery.pending()))
    |> order_by([mi], asc: mi.id)
  end

  defp source_media_direct_status_counts(%Source{} = source) do
    from(mi in MediaQuery.new(),
      where: ^MediaQuery.for_source(source),
      group_by:
        fragment(
          """
          CASE
            WHEN ? IS NOT NULL THEN 'downloaded'
            WHEN ? IS NOT NULL OR ? IS NOT NULL THEN 'unavailable'
            WHEN ? IS NOT NULL OR ? = 'permanent' THEN 'failed'
            WHEN ? THEN 'prevented'
            ELSE 'skipped'
          END
          """,
          mi.media_filepath,
          mi.unavailable_at,
          mi.culled_at,
          mi.last_error,
          mi.error_type,
          mi.prevent_download
        ),
      select: %{
        status:
          fragment(
            """
            CASE
              WHEN ? IS NOT NULL THEN 'downloaded'
              WHEN ? IS NOT NULL OR ? IS NOT NULL THEN 'unavailable'
              WHEN ? IS NOT NULL OR ? = 'permanent' THEN 'failed'
              WHEN ? THEN 'prevented'
              ELSE 'skipped'
            END
            """,
            mi.media_filepath,
            mi.unavailable_at,
            mi.culled_at,
            mi.last_error,
            mi.error_type,
            mi.prevent_download
          ),
        count: count(mi.id)
      }
    )
    |> Repo.all()
    |> Enum.into(%{}, fn %{status: status, count: count} -> {direct_status_key(status), count} end)
  end

  defp direct_status_key("downloaded"), do: :downloaded
  defp direct_status_key("unavailable"), do: :unavailable
  defp direct_status_key("failed"), do: :failed
  defp direct_status_key("prevented"), do: :prevented
  defp direct_status_key("skipped"), do: :skipped

  @doc "Returns whether the first downloaded artifact is still awaiting verified completion."
  def pending_first_artifact?(%MediaItem{} = item) do
    is_nil(item.media_downloaded_at) and
      (item.watch_postprocessing_pending or not is_nil(item.watch_enrollment_pending_at) or
         (not is_nil(item.watch_download_started_at) and FirstArtifact.pending?(item)))
  end

  defp maybe_protect_watched_record(%MediaItem{} = media_item) do
    case {pending_first_artifact?(media_item), MediaWatch.get_watch_for_media_item(media_item.id)} do
      {true, _} -> {:error, :watch_tombstone_required}
      {_, %{released_at: nil}} -> {:error, :watch_tombstone_required}
      _ -> :ok
    end
  end

  # A keep-files delete must not detach the last discoverable path from an
  # unenclosed watched original. The tombstone/kept-path workflow is not yet
  # approved, so fail closed instead of silently orphaning those bytes.
  defp maybe_protect_watched_active_files(%MediaItem{} = media_item, false) do
    if MediaWatch.watched?(media_item.id) or pending_first_artifact?(media_item),
      do: {:error, :watch_tombstone_required},
      else: :ok
  end

  defp maybe_protect_watched_active_files(%MediaItem{} = media_item, true) do
    if pending_first_artifact?(media_item) do
      {:error, :watch_hold}
    else
      case MediaWatch.allow_active_file_deletion(media_item) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("Refusing to delete watched active files for media item ##{media_item.id}: #{inspect(reason)}")
          {:error, :watch_hold}
      end
    end
  end

  defp allow_file_deletion(item, reason) when reason in [:retention, :download_cutoff, :keep_newest] do
    if Source.archived?(Repo.get!(Source, item.source_id)), do: {:error, :archived_source}, else: :ok
  end

  defp allow_file_deletion(_item, _reason), do: :ok

  defp with_file_deletion_fence(item, fun) do
    MediaWatch.with_deletion_fence(item, fn fresh ->
      if Repo.in_transaction?() do
        lock_file_cleanup()
        fun.(fresh)
      else
        opts = if Database.sqlite?(), do: [mode: :immediate], else: []

        Repo.transact(
          fn ->
            lock_file_cleanup()
            fun.(Repo.reload!(fresh))
          end,
          opts
        )
      end
    end)
  end

  defp lock_file_cleanup do
    # SQLite already has a write lock. On PostgreSQL, serialize the reference
    # check and unlink across media rows so concurrent cleanup finds the last owner.
    if Database.postgres?(), do: Repo.query!("SELECT pg_advisory_xact_lock(870072)")
    :ok
  end

  defp do_delete_media_files(media_item) do
    mapped_struct = Map.from_struct(media_item)

    MediaItem.filepath_attributes()
    |> Enum.map(fn
      :subtitle_filepaths = field -> Enum.map(mapped_struct[field], fn [_, filepath] -> filepath end)
      field -> List.wrap(mapped_struct[field])
    end)
    |> List.flatten()
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.reject(&FileReferences.shared?(&1, media_item_id: media_item.id))
    |> delete_paths()
  end

  defp delete_internal_metadata_files(media_item) do
    metadata = Repo.preload(media_item, :metadata).metadata || %MediaMetadata{}
    mapped_struct = Map.from_struct(metadata)

    result =
      MediaMetadata.filepath_attributes()
      |> Enum.map(fn field -> mapped_struct[field] end)
      |> Enum.filter(&is_binary/1)
      |> delete_paths()

    case result do
      {:ok, _count} -> :ok
      error -> error
    end
  end

  defp delete_paths(paths) do
    paths
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, 0}, fn path, {:ok, count} ->
      case FilesystemUtils.delete_file_and_remove_empty_directories(path) do
        :ok -> {:cont, {:ok, count + 1}}
        {:error, :enoent} -> {:cont, {:ok, count}}
        {:error, reason} -> {:halt, {:error, {:file_delete_failed, path, reason}}}
      end
    end)
  end

  defp run_user_script(event, media_item) do
    runner = Application.get_env(:pinchflat, :user_script_runner, UserScriptRunner)

    runner.run(event, media_item)
  end

  defp insert_media_item_from_backend_attrs(source, attrs) do
    insert_attrs = maybe_prevent_download_by_default(attrs, source)

    %MediaItem{source: source}
    |> MediaItem.changeset(insert_attrs)
    |> Youtube.persist_acquisition()
    |> case do
      {:ok, %MediaItem{} = media_item} ->
        {:ok, media_item}

      {:error, %Ecto.Changeset{} = changeset} ->
        case insert_attrs.media_id do
          nil ->
            {:error, changeset}

          media_id ->
            case Repo.get_by(MediaItem, source_id: source.id, media_id: media_id) do
              %MediaItem{} = media_item -> update_media_item_from_backend_attrs(media_item, attrs)
              nil -> {:error, changeset}
            end
        end
    end
  end

  defp update_media_item_from_backend_attrs(media_item, attrs) do
    attrs =
      attrs
      |> Map.drop(@fields_to_drop_on_update)
      |> preserve_known_availability(media_item)
      |> preserve_translated_title(media_item)

    media_item
    |> MediaItem.changeset(attrs)
    |> Youtube.persist_acquisition()
  end

  defp maybe_put_translated_title(attrs, nil), do: attrs
  defp maybe_put_translated_title(attrs, translated_title), do: Map.put(attrs, :translated_title, translated_title)

  # A translated title is captured once. Later indexing or downloads must not
  # replace an existing value with an A/B variant.
  defp preserve_translated_title(attrs, %{translated_title: translated_title}) when not is_nil(translated_title) do
    Map.delete(attrs, :translated_title)
  end

  defp preserve_translated_title(attrs, _media_item), do: attrs

  # A later backend response can omit availability while yt-dlp is unable to determine it.
  # Keep a value already captured instead of replacing it with nil.
  defp preserve_known_availability(attrs, %{availability: availability}) when not is_nil(availability) do
    if Map.get(attrs, :availability) == nil, do: Map.delete(attrs, :availability), else: attrs
  end

  defp preserve_known_availability(attrs, _media_item), do: attrs

  defp maybe_prevent_download_by_default(attrs, %Source{collection_type: :playlist, selection_mode: :manual}) do
    attrs = Map.put_new(attrs, :prevent_download, true)

    if Map.get(attrs, :prevent_download) == true do
      Map.put_new(attrs, :download_prevented_reason, :manual)
    else
      attrs
    end
  end

  defp maybe_prevent_download_by_default(attrs, _source), do: attrs

  defp maybe_add_manual_prevention_reason(media_item, attrs) do
    if Map.has_key?(attrs, :prevent_download) and not Map.has_key?(attrs, :download_prevented_reason) do
      prevent_download = normalize_prevent_download(Map.fetch!(attrs, :prevent_download))
      Map.merge(attrs, DownloadState.transition(media_item, {:manual, prevent_download}))
    else
      attrs
    end
  end

  defp normalize_prevent_download(value) when value in [true, false], do: value
  defp normalize_prevent_download(value) when value in ["true", "1"], do: true
  defp normalize_prevent_download(value) when value in ["false", "0"], do: false
  defp normalize_prevent_download(_value), do: false

  defp maybe_sync_playlist_files(media_item) do
    case Repo.preload(media_item, :source).source do
      %Source{collection_type: type, playlist_files: true} = source when type in [:channel, :playlist] ->
        previous_directory =
          if is_binary(media_item.media_filepath),
            do: PlaylistFiles.directory_for(source, [media_item.media_filepath])

        PlaylistFiles.sync(source, previous_directory: previous_directory)

      _source ->
        :ok
    end
  end
end
