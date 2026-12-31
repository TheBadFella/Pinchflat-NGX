defmodule Pinchflat.Sources do
  @moduledoc """
  The Sources context.
  """

  import Ecto.Query, warn: false
  use Pinchflat.Media.MediaQuery
  require Logger

  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.DeletionHistory
  alias Pinchflat.MediaWatch
  alias Pinchflat.Tasks
  alias Pinchflat.Tasks.Task
  alias Pinchflat.Sources.CustomPoster
  alias Pinchflat.Sources.DirectoryMove
  alias Pinchflat.Sources.PlaylistFiles
  alias Pinchflat.Sources.SavedTitleFilter
  alias Pinchflat.Sources.Source
  alias Pinchflat.Sources.SourceDeletionWorker
  alias Pinchflat.Media.FileReferences
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Profiles.MediaProfile
  alias Pinchflat.Settings.CookieFile
  alias Pinchflat.YtDlp.MediaCollection
  alias Pinchflat.Metadata.SourceMetadata
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.Downloading.DownloadingHelpers
  alias Pinchflat.Downloading.DownloadOptionBuilder
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.SlowIndexing.SlowIndexingHelpers
  alias Pinchflat.SlowIndexing.PlaylistCheckCache
  alias Pinchflat.FastIndexing.FastIndexingHelpers
  alias Pinchflat.Metadata.SourceMetadataStorageWorker
  alias Pinchflat.Settings
  alias Pinchflat.Settings.PendingMediaItemOptions
  alias Pinchflat.Settings.ScopedYtDlpOptions

  @selection_limit 500
  @cookie_behaviours [:disabled, :when_needed, :all_operations]

  @automated_metadata_lock_fields %{
    custom_name: :custom_name_locked,
    description: :description_locked
  }

  @playlist_file_sync_fields ~w(
    playlist_files
    excluded_playlist_ids
    playlist_filter_mode
    download_subdirectory
    output_path_template_override
    output_path_template_shorts_override
    media_profile_id
    custom_name
    collection_name
    collection_id
    collection_type
    playlist_subfolders
  )a

  @doc """
  Pauses downloads for up to #{@selection_limit} available sources without disabling monitoring
  or deleting files. Rejects the entire selection if any source is unavailable.

  Returns {:ok, [%Source{}]} | {:error, term()}
  """
  def pause_selected_sources(ids),
    do: switch_off_selected_sources(ids, %{download_media: false}, run_post_commit_tasks: false)

  @doc """
  Stops up to #{@selection_limit} available sources, as Stop All does for one: monitoring and
  downloads turn off and queued and running downloads are cancelled. Files are kept. Rejects the
  entire selection if any source is unavailable.

  Returns {:ok, [%Source{}]} | {:error, term()}
  """
  def stop_selected_sources(ids), do: switch_off_selected_sources(ids, %{enabled: false, download_media: false}, [])

  defp switch_off_selected_sources(ids, attrs, opts) do
    result =
      Repo.transaction(fn ->
        case get_selected_sources(ids, lock: true) do
          {:ok, sources} ->
            Enum.map(sources, fn source ->
              case update_source(source, attrs, opts) do
                {:ok, updated} -> updated
                {:error, changeset} -> Repo.rollback(changeset)
              end
            end)

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, sources} ->
        Enum.each(sources, &DownloadingHelpers.dequeue_pending_download_tasks(&1, include_executing: true))
        {:ok, sources}

      error ->
        error
    end
  end

  @doc """
  Resumes downloads for up to #{@selection_limit} available sources without changing monitoring
  or deleting files. Rejects the entire selection if any source is unavailable.
  Enqueues pending download tasks for enabled sources.

  Returns {:ok, [%Source{}]} | {:error, term()}
  """
  def resume_selected_sources(ids) do
    result =
      Repo.transaction(fn ->
        update_selected_sources(ids, %{download_media: true}, run_post_commit_tasks: false)
      end)

    case result do
      {:ok, sources} ->
        Enum.each(sources, fn source ->
          if source.enabled do
            DownloadingHelpers.enqueue_pending_download_tasks(source)
          end
        end)

        {:ok, sources}

      error ->
        error
    end
  end

  @doc """
  Marks up to #{@selection_limit} available sources for deletion and starts their deletion jobs.
  Downloaded files are kept unless `delete_files: true` is given, matching the source page's
  Delete Source and Delete Source + Files. Rejects the entire selection if any source is
  unavailable or still has watch-protected videos.

  Returns {:ok, [%Source{}]} | {:error, :watch_protected | term()}
  """
  def delete_selected_sources(ids, opts \\ []) do
    delete_files = Keyword.get(opts, :delete_files, false)

    result =
      Repo.transaction(fn ->
        with {:ok, sources} <- get_selected_sources(ids, lock: true),
             false <- Enum.any?(sources, &MediaWatch.deletion_blocked?/1) do
          marked_at = DateTime.utc_now()

          Enum.map(sources, fn source ->
            case update_source(source, %{marked_for_deletion_at: marked_at}, run_post_commit_tasks: false) do
              {:ok, updated} -> updated
              {:error, changeset} -> Repo.rollback(changeset)
            end
          end)
        else
          true -> Repo.rollback(:watch_protected)
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, sources} <- result do
      Enum.each(sources, &SourceDeletionWorker.kickoff(&1, %{delete_files: delete_files}))
      {:ok, sources}
    end
  end

  @doc """
  Updates the media profile for up to #{@selection_limit} available sources.
  Rejects the entire selection if any source is unavailable or if the profile is invalid.

  Returns {:ok, [%Source{}]} | {:error, term()}
  """
  def assign_selected_sources_profile(ids, profile_id) do
    Repo.transaction(fn ->
      case validate_target_profile(profile_id) do
        {:ok, profile} -> update_selected_sources(ids, %{media_profile_id: profile.id})
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Sets the full-index interval for up to #{@selection_limit} selected sources.
  Single video sources keep their fixed schedule and are counted as skipped.

  Returns {:ok, %{updated: integer(), skipped: integer()}} | {:error, term()}
  """
  def set_selected_sources_index_frequency(ids, minutes) when is_integer(minutes) do
    update_selected_collection_indexing(ids, %{index_frequency_minutes: minutes})
  end

  @doc """
  Turns fast indexing on or off for selected channels and playlists.
  Single-video sources are skipped.

  Returns {:ok, %{updated: integer(), skipped: integer()}} | {:error, term()}
  """
  def set_selected_sources_fast_index(ids, enabled) when is_boolean(enabled) do
    update_selected_collection_indexing(ids, %{fast_index: enabled})
  end

  @doc """
  Sets cookie behaviour for up to #{@selection_limit} selected sources through `update_source/2`.
  Sources whose settings fail validation are skipped and counted, with the first error returned.

  Returns {:ok, %{updated: integer(), skipped: integer(), first_error: {Source.t(), term()} | nil}} | {:error, term()}
  """
  def set_selected_sources_cookie_behaviour(ids, behaviour) do
    case parse_cookie_behaviour(behaviour) do
      {:ok, behaviour_atom} ->
        Repo.transaction(fn ->
          case get_selected_sources(ids, lock: true) do
            {:ok, sources} ->
              Enum.reduce(
                sources,
                %{updated: 0, skipped: 0, first_error: nil},
                &set_cookie_behaviour(&1, &2, behaviour_atom)
              )

            {:error, reason} ->
              Repo.rollback(reason)
          end
        end)

      :error ->
        {:error, :invalid_cookie_behaviour}
    end
  end

  defp set_cookie_behaviour(source, acc, behaviour) do
    case update_source(source, %{cookie_behaviour: behaviour}) do
      {:ok, _updated} -> %{acc | updated: acc.updated + 1}
      {:error, reason} -> %{acc | skipped: acc.skipped + 1, first_error: acc.first_error || {source, reason}}
    end
  end

  defp parse_cookie_behaviour(behaviour) when behaviour in @cookie_behaviours, do: {:ok, behaviour}

  defp parse_cookie_behaviour(behaviour) when is_binary(behaviour) do
    case Enum.find(@cookie_behaviours, &(Atom.to_string(&1) == behaviour)) do
      nil -> :error
      atom -> {:ok, atom}
    end
  end

  defp parse_cookie_behaviour(_), do: :error

  defp update_selected_collection_indexing(ids, attrs) do
    Repo.transaction(fn ->
      case get_selected_sources(ids, lock: true) do
        {:ok, sources} ->
          {fixed, changeable} = Enum.split_with(sources, &(&1.collection_type == :video))

          Enum.each(changeable, fn source ->
            case update_source(source, attrs) do
              {:ok, _updated} -> :ok
              {:error, changeset} -> Repo.rollback(changeset)
            end
          end)

          %{updated: length(changeable), skipped: length(fixed)}

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp update_selected_sources(ids, attrs, opts \\ []) do
    case get_selected_sources(ids, lock: true) do
      {:ok, sources} ->
        Enum.map(sources, fn source ->
          case update_source(source, attrs, opts) do
            {:ok, updated} -> updated
            {:error, changeset} -> Repo.rollback(changeset)
          end
        end)

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp validate_target_profile(profile_id) when is_binary(profile_id) do
    if Regex.match?(~r/^[1-9][0-9]{0,17}$/, profile_id),
      do: validate_target_profile(String.to_integer(profile_id)),
      else: {:error, :invalid_profile}
  end

  defp validate_target_profile(profile_id) when is_integer(profile_id) and profile_id in 1..999_999_999_999_999_999 do
    query = from p in MediaProfile, where: p.id == ^profile_id and is_nil(p.marked_for_deletion_at)

    query = if Pinchflat.Database.postgres?(), do: lock(query, "FOR SHARE"), else: query

    case Repo.one(query) do
      %MediaProfile{} = profile -> {:ok, profile}
      nil -> {:error, :invalid_profile}
    end
  end

  defp validate_target_profile(_profile_id), do: {:error, :invalid_profile}

  @doc """
  Returns the ids of the given sources that have download jobs running or waiting to run.
  Queued jobs count too, so a status shown from this stays steady between items in a batch.

  Returns MapSet.t()
  """
  def downloading_source_ids([]), do: MapSet.new()

  def downloading_source_ids(source_ids) do
    from(t in Task,
      join: j in assoc(t, :job),
      join: mi in assoc(t, :media_item),
      where: mi.source_id in ^source_ids,
      where: j.state in ["executing", "available"],
      where: fragment("? LIKE ?", j.worker, ^"%.MediaDownloadWorker"),
      distinct: true,
      select: mi.source_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  Returns the most sources a bulk action accepts at once.
  """
  def selection_limit, do: @selection_limit

  @doc """
  Loads up to #{@selection_limit} selected sources, rejecting the selection if any source or
  profile is being deleted. Use `lock: true` within a transaction when updating.

  Returns {:ok, [%Source{}]} | {:error, :invalid_selection | :unavailable_source}
  """
  def get_selected_sources(ids, opts \\ [])

  def get_selected_sources(ids, opts) when is_list(ids) and length(ids) in 1..@selection_limit do
    if Enum.all?(ids, &(is_binary(&1) and Regex.match?(~r/^[1-9][0-9]{0,17}$/, &1))) do
      ids = ids |> Enum.map(&String.to_integer/1) |> Enum.uniq()

      profiles = from p in MediaProfile, where: is_nil(p.marked_for_deletion_at), select: p.id

      query =
        from s in Source,
          where: s.id in ^ids and is_nil(s.marked_for_deletion_at) and s.media_profile_id in subquery(profiles),
          order_by: s.id

      query =
        if Keyword.get(opts, :lock, false) and Pinchflat.Database.postgres?(),
          do: lock(query, "FOR UPDATE"),
          else: query

      sources = Repo.all(query)
      if length(sources) == length(ids), do: {:ok, sources}, else: {:error, :unavailable_source}
    else
      {:error, :invalid_selection}
    end
  end

  def get_selected_sources(_ids, _opts), do: {:error, :invalid_selection}

  @doc """
  Returns the configured path to the shared cookie file.

  Returns binary()
  """
  def cookie_file_path do
    CookieFile.filepath()
  end

  @doc """
  Returns whether the shared cookie file exists on disk.

  Returns boolean()
  """
  def cookie_file_exists? do
    File.exists?(cookie_file_path())
  end

  @doc """
  Returns whether the shared cookie file exists and has non-whitespace contents.

  Returns boolean()
  """
  def cookie_file_configured? do
    CookieFile.present?()
  end

  @doc """
  Reads the shared cookie file.

  Returns {:ok, binary()} | {:error, any()}
  """
  def read_cookie_file do
    CookieFile.read()
  end

  @doc """
  Checks titles against a title filter regex with the database matcher that
  decides which media is downloaded, so the answer matches real behaviour on
  both SQLite and PostgreSQL.

  Returns {:ok, [%{title: binary(), match: boolean()}]} | {:error, binary()}
  """
  def test_title_filter(regex, titles) when is_binary(regex) and is_list(titles) do
    sql = if Pinchflat.Database.postgres?(), do: "SELECT $1::text ~ $2::text", else: "SELECT regexp_like(?1, ?2)"

    # shortcut: one query per title, fine for the capped lists the form sends; batch if the caps grow
    {:ok,
     Enum.map(titles, fn title ->
       %{rows: [[match]]} = Repo.query!(sql, [title, regex])
       %{title: title, match: match in [true, 1]}
     end)}
  rescue
    error in [Exqlite.Error, Postgrex.Error] -> {:error, Exception.message(error)}
  end

  @doc """
  Lists the saved title filters, ordered by name.

  Returns [%SavedTitleFilter{}]
  """
  def list_saved_title_filters do
    SavedTitleFilter
    |> order_by([f], asc: f.name, asc: f.id)
    |> Repo.all()
  end

  @doc """
  Stores a new title filter under a name that no other stored filter uses. The
  regex must be one the database can use, checked the same way as a source's
  title filter.

  Returns {:ok, %SavedTitleFilter{}} | {:error, %Ecto.Changeset{}}
  """
  def create_saved_title_filter(attrs) do
    %SavedTitleFilter{}
    |> SavedTitleFilter.changeset(attrs)
    |> validate_saved_title_filter_name_available()
    |> validate_saved_title_filter_regex()
    |> Repo.insert()
  end

  @doc """
  Replaces the regex of a stored title filter, keeping its name. The regex is
  checked the same way as when the filter was stored.

  Returns {:ok, %SavedTitleFilter{}} | {:error, %Ecto.Changeset{}} | {:error, :not_found}
  """
  def update_saved_title_filter(id, attrs) do
    case Repo.get(SavedTitleFilter, id) do
      nil ->
        {:error, :not_found}

      saved_title_filter ->
        saved_title_filter
        |> SavedTitleFilter.changeset(Map.take(attrs, ["regex", :regex]))
        |> validate_saved_title_filter_regex()
        |> Repo.update()
    end
  end

  @doc """
  Deletes a saved title filter by id.

  Returns {:ok, %SavedTitleFilter{}} | {:error, :not_found}
  """
  def delete_saved_title_filter(id) do
    case Repo.get(SavedTitleFilter, id) do
      nil -> {:error, :not_found}
      saved_title_filter -> Repo.delete(saved_title_filter)
    end
  end

  @doc """
  Checks unsaved title and description filter settings against a source's most
  recently published indexed media, with the matcher that decides which media
  is downloaded.

  Returns {:ok, [%{title: binary(), match: boolean()}]} | {:error, binary()}
  """
  def test_text_filters(source_id, settings, limit) do
    draft_source =
      from(s in Source,
        select: %{
          id: s.id,
          title_language: s.title_language,
          title_filter_regex: type(^settings.title_filter_regex, :string),
          description_filter_regex: type(^settings.description_filter_regex, :string),
          text_filter_operator: type(^to_string(settings.text_filter_operator), :string),
          match_description_hashtags: type(^Map.get(settings, :match_description_hashtags, false), :boolean)
        }
      )

    results =
      from(mi in MediaItem,
        join: source in subquery(draft_source),
        on: source.id == mi.source_id,
        where: mi.source_id == ^source_id and not is_nil(mi.title),
        order_by: [desc: mi.uploaded_at, desc: mi.id],
        limit: ^limit,
        select: ^%{title: dynamic([mi], mi.title), match: MediaQuery.matches_source_text_filters()}
      )
      |> Repo.all()

    {:ok, Enum.map(results, &%{&1 | match: &1.match in [true, 1]})}
  rescue
    error in [Exqlite.Error, Postgrex.Error] -> {:error, Exception.message(error)}
  end

  @doc """
  Checks one sample video's title and description against draft text filter
  settings with the same database matcher that decides which media is
  downloaded, so a filter that depends on the description can be tried before
  anything is indexed.

  Returns {:ok, boolean()} | {:error, binary()}
  """
  def test_text_filter_sample(settings, title, description) do
    draft_source = [
      %{
        id: 0,
        title_language: nil,
        title_filter_regex: settings.title_filter_regex,
        description_filter_regex: settings.description_filter_regex,
        text_filter_operator: to_string(settings.text_filter_operator),
        match_description_hashtags: Map.get(settings, :match_description_hashtags, false)
      }
    ]

    draft_source_types = %{
      id: :integer,
      title_language: :string,
      title_filter_regex: :string,
      description_filter_regex: :string,
      text_filter_operator: :string,
      match_description_hashtags: :boolean
    }

    sample = [%{source_id: 0, title: title, translated_title: nil, description: description}]
    sample_types = %{source_id: :integer, title: :string, translated_title: :string, description: :string}

    match =
      from(mi in values(sample, sample_types),
        join: source in values(draft_source, draft_source_types),
        on: source.id == mi.source_id,
        select: ^MediaQuery.matches_source_text_filters()
      )
      |> Repo.one!()

    {:ok, match in [true, 1]}
  rescue
    error in [Exqlite.Error, Postgrex.Error] -> {:error, Exception.message(error)}
  end

  @doc """
  Writes contents to the shared cookie file, creating parent directories as needed.

  Returns :ok | {:error, any()}
  """
  def write_cookie_file(contents) when is_binary(contents) do
    CookieFile.save(contents, allow_blank: true)
  end

  @doc """
  Copies an uploaded file into the shared cookie file path, creating parent directories as needed.

  Returns :ok | {:error, any()}
  """
  def save_uploaded_cookie_file(%Plug.Upload{path: source_path}) do
    CookieFile.save_from_path(source_path)
  end

  @doc """
  Counts the currently downloaded items a source would lose at the next cleanup
  if its keep-newest limit became `target_count`.

  Only items the cleanup itself would delete are counted: downloaded, not
  `prevent_culling`, not watch-protected, outside the newest `target_count`
  counted items, and without an active download job. Watch-protected items
  occupy a counted slot but are never counted as removable.

  Returns integer()
  """
  def count_removable_media_for_keep_newest(%Source{} = source, target_count)
      when is_integer(target_count) and target_count > 0 do
    MediaQuery.new()
    |> where(^MediaQuery.removable_beyond_keep_newest(source.id, target_count))
    |> Repo.aggregate(:count)
  end

  def count_removable_media_for_keep_newest(%Source{}, _target_count), do: 0

  @doc """
  Returns the relevant output path template for a source.
  Shorts prefer the source's Shorts override, then the profile's Shorts template.
  Without a Shorts template, uses the primary source override or profile template.
  Omitting the media item always selects the primary template.

  Returns binary()
  """
  def output_path_template(source, media_item_or_short \\ nil)

  def output_path_template(%Source{} = source, %MediaItem{short_form_content: short?}) do
    output_path_template(source, short?)
  end

  def output_path_template(%Source{} = source, short?) do
    source = Repo.preload(source, :media_profile)
    primary = source.output_path_template_override || source.media_profile.output_path_template

    if short? == true do
      source.output_path_template_shorts_override || source.media_profile.output_path_template_shorts || primary
    else
      primary
    end
  end

  @doc """
  Returns a boolean indicating whether or not cookies should be used for a given operation.

  Returns boolean()
  """
  def use_cookies?(%Source{cookie_site: site}, _operation) when is_binary(site) and site != "", do: false

  def use_cookies?(source, operation) when operation in [:indexing, :downloading, :metadata, :error_recovery] do
    case source.cookie_behaviour do
      :disabled -> false
      :all_operations -> true
      :when_needed -> operation in [:indexing, :error_recovery]
    end
  end

  @doc """
  Resolves yt-dlp runner cookie options for `source` and `operation`, invoking
  `fun` with those options merged into `:base_opts`.

  When `source.cookie_site` is set, an isolated snapshot of that site's cookie
  file is passed as `:cookies_filepath` with `use_cookies: false`. Otherwise
  `use_cookies` is resolved from `use_cookies?/2`.
  """
  def with_cookie_options(source, operation, opts \\ [], fun)

  def with_cookie_options(%Source{cookie_site: site}, _operation, opts, fun)
      when is_binary(site) and site != "" and is_function(fun, 1) do
    base_opts = Keyword.get(opts, :base_opts, [])

    if Keyword.get(opts, :cookie_compatible?, true) do
      Pinchflat.OtherSites.SiteCookies.with_runner_options(site, base_opts, fun)
    else
      fun.(Keyword.merge(base_opts, use_cookies: false))
    end
  end

  def with_cookie_options(source, operation, opts, fun) when is_function(fun, 1) do
    base_opts = Keyword.get(opts, :base_opts, [])
    force_use_cookies = Keyword.get(opts, :force_use_cookies, false)
    cookie_compatible? = Keyword.get(opts, :cookie_compatible?, true)
    should_use = (force_use_cookies || use_cookies?(source, operation)) && cookie_compatible?
    fun.(Keyword.merge(base_opts, use_cookies: should_use))
  end

  @doc """
  Returns the list of sources. Returns [%Source{}, ...]
  """
  def list_sources do
    Repo.all(Source)
  end

  @doc """
  Returns sources whose custom name or collection name contains `term`, ignoring case.
  Blank terms return no sources. Only the fields needed to list and link a source are loaded.

  Options:
    - `:limit` - maximum number of sources (default 5)

  Returns [%Source{}, ...]
  """
  def search_sources(term, opts \\ []) do
    excluded_ids = Keyword.get(opts, :exclude_ids, [])

    case Pinchflat.Utils.StringUtils.contains_like_pattern(term) do
      nil ->
        []

      pattern ->
        from(s in Source,
          where: s.id not in ^excluded_ids,
          where:
            fragment("lower(?) LIKE ? ESCAPE '\\'", s.custom_name, ^pattern) or
              fragment("lower(?) LIKE ? ESCAPE '\\'", s.collection_name, ^pattern),
          order_by: [asc: s.custom_name, asc: s.id],
          limit: ^Keyword.get(opts, :limit, 5),
          select: struct(s, [:id, :uuid, :custom_name, :collection_name, :collection_type, :last_indexed_at])
        )
        |> Repo.all()
    end
  end

  @doc """
  Preloads associations used by API serialization.

  Returns [%Source{}, ...] | %Source{}.
  """
  def preload_api_assocs(sources) do
    Repo.preload(sources, :media_profile)
  end

  @doc """
  Returns the list of sources for a media_profile.

  Returns [%Source{}, ...]
  """
  def list_sources_for(%MediaProfile{} = media_profile) do
    Repo.all(from s in Source, where: s.media_profile_id == ^media_profile.id)
  end

  @doc """
  Gets a single source.

  Returns %Source{}. Raises `Ecto.NoResultsError` if the Source does not exist.
  """
  def get_source!(id), do: Repo.get!(Source, id)

  @image_fields %{banner: :banner_filepath, poster: :poster_filepath, fanart: :fanart_filepath}

  @doc """
  Resolves the on-disk path for a source's artwork of the given type
  (`:banner`, `:poster`, or `:fanart`). Prefers the source's own copy (written
  when `download_source_images` is enabled) and falls back to the copy stored
  alongside the source metadata. Returns the path string, or nil when neither is
  set. Does not check that the file actually exists on disk.

  Returns binary() | nil
  """
  def image_filepath(%Source{} = source, type) when is_map_key(@image_fields, type) do
    field = @image_fields[type]
    source = Repo.preload(source, :metadata)
    custom_filepath = if type == :poster, do: CustomPoster.filepath(source)

    custom_filepath || Map.get(source, field) || (source.metadata && Map.get(source.metadata, field))
  end

  @doc """
  Returns the media-item counts for each tab on the source show page, plus the
  total on-disk byte size of the downloaded (Library) items, in a single round
  trip: `%{pending: n, library: n, skipped: n, library_bytes: b}`.

  Each count uses the exact same predicate as the tab it labels (the `pending`
  and `library` tabs share `MediaQuery.pending/0` and `MediaQuery.downloaded/0`,
  and `skipped` is everything that is neither) so a badge can never disagree with
  its list. `library_bytes` sums the stored `media_size_bytes` (no filesystem
  calls).

  Note `pending` is an *eligibility* count — media this source's rules say should
  be downloaded — not a count of live Oban jobs. An eligible item with no download
  job (downloads disabled, job cancelled/pruned) still counts, which is why the UI
  says "Pending" rather than "Queued".

  Returns %{pending: integer(), library: integer(), skipped: integer(), library_bytes: integer()}
  """
  def tab_counts(%Source{} = source) do
    pending = MediaQuery.pending()
    downloaded = MediaQuery.downloaded()
    skipped = dynamic(not (^downloaded) and not (^pending))

    base =
      MediaQuery.new()
      |> MediaQuery.require_assoc(:media_profile)
      |> where(^MediaQuery.for_source(source))

    # ONE pass over the source's media items: each tab is a conditional aggregate
    # over the same scan rather than its own query (or its own branch of a union,
    # which would still read the rows three times).
    library_bytes =
      dynamic(
        [mi],
        type(fragment("COALESCE(SUM(CASE WHEN ? THEN ? ELSE 0 END), 0)", ^downloaded, mi.media_size_bytes), :integer)
      )

    counts = %{
      pending: count_where(pending),
      library: count_where(downloaded),
      skipped: count_where(skipped),
      library_bytes: library_bytes
    }

    Repo.one(select(base, ^counts))
  end

  defp count_where(condition) do
    dynamic(fragment("COALESCE(SUM(CASE WHEN ? THEN 1 ELSE 0 END), 0)", ^condition))
  end

  @doc """
  Returns a coarse health status for the source, used by the header status pill:

    - `:paused` — the source is disabled (indexing/downloads won't run)
    - `:error` — enabled, but an indexing or download job for it is currently
      failing (in a `retryable` or `discarded` state)
    - `:active` — enabled and nothing is failing

  `:indexing_failed?` can be injected via `opts` by a caller that has already
  resolved it (the source page renders the pill and the blocking-conditions
  banner from the same request, and both need the answer).

  Returns :active | :paused | :error
  """
  def status(source, opts \\ [])

  def status(%Source{enabled: false}, _opts), do: :paused

  def status(%Source{} = source, opts) do
    indexing_failed? = Keyword.get_lazy(opts, :indexing_failed?, fn -> indexing_failing?(source) end)

    if indexing_failed? or download_failing?(source), do: :error, else: :active
  end

  @doc """
  Whether the most recent job of either indexing chain (fast or slow) is failing.

  Public because both `status/1` and `blocking_conditions/2` need it and it costs
  a query — a caller rendering both can resolve it once and inject it.

  Returns boolean()
  """
  # Indexing tasks are attached to the source directly. The slow/fast indexing
  # chains are self-perpetuating, so a discarded job can linger for weeks (until
  # Oban prunes it) even after a newer run recovered — only the LATEST indexing
  # job's state reflects current health.
  #
  # Fast and slow indexing are INDEPENDENT chains, so health is judged per worker:
  # a successful RSS fast index must not paper over a dead slow-indexing chain (or
  # vice versa). The source is failing if either chain's most recent job is bad.
  def indexing_failing?(%Source{} = source) do
    latest_per_worker =
      from(t in Task,
        join: j in assoc(t, :job),
        where: t.source_id == ^source.id,
        where: fragment("? LIKE '%IndexingWorker'", j.worker),
        group_by: j.worker,
        select: %{latest_job_id: max(j.id)}
      )

    from(sub in subquery(latest_per_worker),
      join: j in Oban.Job,
      on: j.id == sub.latest_job_id,
      where: j.state in ["retryable", "discarded"]
    )
    |> Repo.exists?()
  end

  # Download tasks are attached through media items (their own `source_id` is
  # null), so join through `media_items`. For each item only its most recent
  # download job matters — a successful re-download must not stay overshadowed by
  # an earlier discarded attempt.
  defp download_failing?(%Source{} = source) do
    latest_per_item =
      from(t in Task,
        join: j in assoc(t, :job),
        join: mi in assoc(t, :media_item),
        where: mi.source_id == ^source.id,
        where: fragment("? LIKE '%.MediaDownloadWorker'", j.worker),
        group_by: mi.id,
        select: %{latest_job_id: max(j.id)}
      )

    from(sub in subquery(latest_per_item),
      join: j in Oban.Job,
      on: j.id == sub.latest_job_id,
      where: j.state in ["retryable", "discarded"]
    )
    |> Repo.exists?()
  end

  @doc """
  Everything currently standing between this source and a downloaded file, in
  order of how fundamental it is. Powers the "why is nothing downloading?" banner
  on the source page, which renders only the first entry.

  Returns `[%{code: atom(), message: binary()}, ...]`, **empty for a healthy
  source** — no news is good news, there is deliberately no `:all_good` code.

  A **paused source returns no conditions at all**. Being paused isn't a problem
  to diagnose — it's a state the user chose, and the header already says so with
  a status pill and a resume button. Everything downstream of it (nothing
  indexed, nothing downloaded) is a consequence rather than a cause, so a banner
  there would only restate the pill.

  Checked in order:

    - `:downloads_disabled` — indexes, but `download_media` is off
    - `:indexing_failed` — the latest run of an indexing chain is failing. Ranked
      **above** the nothing-indexed conditions because it explains them: a first
      index that is retrying or gave up would otherwise be reported as "being
      indexed, please wait" or "hasn't been indexed yet", hiding the actual error
      and the diagnostics link behind a description of its symptom
    - `:index_pending` — nothing indexed yet, but an index is already queued or
      running (and not failing). Distinct from `:never_indexed` because there's
      nothing to do but wait; offering a "check for new videos" button here just
      invites a duplicate of the job that's already on its way
    - `:never_indexed` — nothing indexed and no index job in flight either
    - `:index_found_nothing` — an index ran and turned up nothing
    - `:cutoff_excludes_everything` — everything indexed was excluded, and
      specifically by the download cutoff date, which is worth naming separately
      since it's the usual culprit
    - `:all_filtered_out` — ...or by the other filters
    - `:queue_paused` — the download queue is paused (a reconcile or database
      compaction reserving its quiet window)
    - `:storage_directory_unwritable` — nothing can be written to disk

  The two cutoff/filter conditions are mutually exclusive, as are the three
  nothing-indexed ones, so their relative order doesn't matter.

  The two conditions that probe the world outside the database (the queue state
  and the filesystem) are injectable via `opts` (`:queue_paused?`,
  `:storage_directory_writable?`) so this stays a pure function of its inputs
  under test. Callers in the app pass nothing and get the real probes.
  `:tab_counts` and `:indexing_failed?` are injectable for the same reason a
  caller would want to: the source page has already paid for both.
  """
  def blocking_conditions(source, opts \\ [])

  def blocking_conditions(%Source{enabled: false}, _opts), do: []

  def blocking_conditions(%Source{} = source, opts) do
    counts = Keyword.get_lazy(opts, :tab_counts, fn -> tab_counts(source) end)
    queue_paused? = Keyword.get_lazy(opts, :queue_paused?, &download_queue_paused?/0)

    directory_writable? =
      Keyword.get_lazy(opts, :storage_directory_writable?, fn -> storage_directory_writable?(source) end)

    total = counts.pending + counts.library + counts.skipped
    nothing_indexed_yet = total == 0 && is_nil(source.last_indexed_at)
    # Each of these costs a query, so they're resolved once up front rather than
    # inline in the (eagerly evaluated) list below — including `index_in_flight?`,
    # which two mutually exclusive entries would otherwise each ask for
    indexing_failed? = Keyword.get_lazy(opts, :indexing_failed?, fn -> indexing_failing?(source) end)
    index_in_flight? = nothing_indexed_yet && not indexing_failed? && indexing_in_flight?(source)
    nothing_downloadable? = total > 0 && counts.pending == 0 && counts.library == 0
    cutoff_excludes_everything? = nothing_downloadable? && everything_before_cutoff?(source, counts)

    [
      not source.download_media &&
        "This source is set to index only — new media is cataloged but never downloaded."
        |> then(&{:downloads_disabled, &1}),
      indexing_failed? &&
        {:indexing_failed, "The most recent indexing run for this source failed, so new media isn't being discovered."},
      index_in_flight? &&
        {:index_pending,
         "This source is being indexed for the first time. Media will start appearing here as it's found — large channels can take a while."},
      nothing_indexed_yet && not indexing_failed? && not index_in_flight? &&
        {:never_indexed, "This source hasn't been indexed yet, so there's nothing to download."},
      total == 0 && source.last_indexed_at &&
        {:index_found_nothing,
         "The last index of this source found no media at all. Check that its URL still points at a channel or playlist with content."},
      cutoff_excludes_everything? &&
        {:cutoff_excludes_everything,
         "Every indexed item was published before this source's download cutoff date, so nothing qualifies for download."},
      nothing_downloadable? && not cutoff_excludes_everything? &&
        {:all_filtered_out,
         "All #{counts.skipped} indexed items were excluded by this source's filters. The Skipped tab says why for each one."},
      queue_paused? &&
        {:queue_paused,
         "The download queue is paused. This happens while a file reconcile or database compaction reserves a quiet window, and lifts on its own when that finishes."},
      not directory_writable? &&
        {:storage_directory_unwritable,
         "Pinchflat-ngx can't write to #{storage_directory(source)}, so no download can be saved. Check the volume's permissions."}
    ]
    |> Enum.filter(&is_tuple/1)
    |> Enum.map(fn {code, message} -> %{code: code, message: message} end)
  end

  # Whether an indexing run is already queued, scheduled, or underway. A source
  # kicks off its first index on creation, so this is true for essentially every
  # freshly-added source — which is exactly when a "check for new videos" prompt
  # would be worst: the work is already on its way.
  defp indexing_in_flight?(%Source{} = source) do
    from(t in Task,
      join: j in assoc(t, :job),
      where: t.source_id == ^source.id,
      where: fragment("? LIKE '%IndexingWorker'", j.worker),
      where: j.state in ["available", "scheduled", "executing", "retryable"]
    )
    |> Repo.exists?()
  end

  # Only meaningful when everything is already skipped: is the download cutoff
  # date the thing doing the excluding, rather than the duration/title/format
  # filters? Reuses the same query fragment the Skipped tab's reason filter uses,
  # so this can't disagree with the per-row reason shown there.
  defp everything_before_cutoff?(%Source{} = source, counts) do
    case Source.effective_download_cutoff_date(source) do
      nil ->
        false

      _cutoff_date ->
        before_cutoff_count =
          MediaQuery.new()
          |> MediaQuery.require_assoc(:source)
          |> where(^MediaQuery.for_source(source))
          |> where(^dynamic(not (^MediaQuery.upload_date_after_source_cutoff()) and not (^MediaQuery.downloaded())))
          |> Repo.aggregate(:count)

        before_cutoff_count > 0 and before_cutoff_count == counts.skipped
    end
  end

  # Oban's queue state lives in memory, not the database. In test (and any other
  # environment without running queues) `check_queue` raises, which is not a
  # blocked download — treat anything unanswerable as "not paused".
  defp download_queue_paused?() do
    case Oban.check_queue(queue: :media_fetching) do
      %{paused: paused} -> !!paused
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  # Where this source's downloads actually land. Pinchflat-ngx writes all downloads
  # under `media_directory` (see `DownloadOptionBuilder`).
  defp storage_directory(%Source{} = _source) do
    Application.get_env(:pinchflat, :media_directory)
  end

  # One `stat` per page render, not per media item. This reports the mode bits
  # rather than attempting a probe write, which would mean touching the media
  # volume every time someone opens a source page.
  defp storage_directory_writable?(%Source{} = source) do
    case File.stat(storage_directory(source)) do
      {:ok, %{access: access}} -> access in [:write, :read_write]
      # A missing or unreadable directory is its own kind of unwritable
      _ -> false
    end
  end

  @doc """
  Refreshes an unlocked video's title only if its identity and name still match
  the snapshot used to fetch metadata. Returns the reloaded source.
  """
  def refresh_video_metadata_title(%Source{collection_type: :video} = source, title) when is_binary(title) do
    if String.trim(title) != "" do
      from(s in Source,
        where:
          s.id == ^source.id and s.collection_type == :video and
            s.collection_id == ^source.collection_id and s.original_url == ^source.original_url and
            s.custom_name == ^source.custom_name and s.custom_name_locked == false
      )
      |> Repo.update_all(set: [custom_name: title, updated_at: DateTime.utc_now() |> DateTime.truncate(:second)])
    end

    Repo.reload!(source)
  end

  def refresh_video_metadata_title(source, _title), do: source

  @doc """
  Resolves an intake-generated single-video name without replacing a manual name
  or a locked name. The database condition protects edits made during indexing.
  Returns the reloaded source.
  """
  def resolve_intake_video_title(%Source{collection_type: :video} = source, video_id, title)
      when is_binary(title) and video_id == source.collection_id do
    placeholder = "YouTube Video #{source.collection_id}"

    if String.trim(title) != "" do
      from(s in Source,
        where:
          s.id == ^source.id and s.collection_type == :video and s.collection_id == ^video_id and
            s.custom_name == ^placeholder and
            s.collection_name == ^placeholder and s.custom_name_locked == false
      )
      |> Repo.update_all(
        set: [custom_name: title, collection_name: title, updated_at: DateTime.utc_now() |> DateTime.truncate(:second)]
      )
    end

    Repo.reload!(source)
  end

  def resolve_intake_video_title(source, _video_id, _title), do: Repo.reload!(source)

  @doc """
  Creates a source. May attempt to pull additional source details from the
  original_url (if provided). Will attempt to start indexing the source's
  media if successfully inserted.

  Runs an initial `change_source` check to ensure most of the source is valid
  before making an expensive API call. Runs it through `Repo.insert` even
  though we know it's going to fail so it picks up any addl. database errors
  and fulfills our return contract.

  You can pass options to control the behavior of the function:
    - `run_post_commit_tasks` (default: true) - If false, the function will not
      enqueue any tasks in `commit_and_handle_tasks`.

  Returns {:ok, %Source{}} | {:error, %Ecto.Changeset{}}
  """
  def create_source(attrs, opts \\ []) do
    attrs = put_default_cookie_behaviour(attrs)

    case change_source(%Source{}, attrs, :initial) do
      %Ecto.Changeset{valid?: true} ->
        %Source{}
        |> maybe_change_source_from_url(attrs)
        |> maybe_disable_recurring_indexing_for_single_video()
        |> maybe_enable_manual_selection(opts)
        |> commit_and_handle_tasks(opts)

      changeset ->
        Repo.insert(changeset)
    end
  end

  @doc """
  Creates an archived YouTube channel without remote lookup or indexing jobs.
  """
  def create_archived_channel(attrs) do
    attrs |> Source.archived_channel_changeset() |> Repo.insert()
  end

  @doc """
  Archives an existing channel while preserving its files and source settings.
  Refuses the conversion while jobs that can change the channel are running.
  """
  def archive_channel(%Source{id: id}) do
    :global.trans({__MODULE__.DirectoryMove, self()}, fn ->
      with_move_queues_paused(fn ->
        source = get_source!(id)

        cond do
          source.collection_type != :channel or Source.other_site?(source) ->
            {:error, :not_youtube_channel}

          not is_nil(source.marked_for_deletion_at) ->
            {:error, :source_being_deleted}

          Source.archived?(source) ->
            {:ok, source}

          archive_jobs_running?(source) ->
            {:error, :source_jobs_running}

          true ->
            source
            |> Ecto.Changeset.change(archived_at: DateTime.utc_now(:second), enabled: false, download_media: false)
            |> commit_and_handle_tasks(run_post_commit_tasks: false)
        end
      end)
    end)
  end

  @doc """
  Activates an archive if YouTube resolves the same channel.
  Automatic downloading stays off until explicitly enabled.
  """
  def activate_archived_channel(%Source{archived_at: archived_at} = source) when not is_nil(archived_at) do
    opts =
      DownloadOptionBuilder.player_client_options(source.player_client) ++ Pinchflat.YtDlp.PoTokenProvider.options()

    lookup = [source_type: :channel, use_cookies: source.cookie_behaviour == :all_operations, skip_sleep_interval: true]
    channel_id = source.collection_id

    with {:ok, %{channel_id: ^channel_id} = details} <-
           MediaCollection.get_source_details(source.original_url, opts, lookup),
         :channel <- detected_source_type(details) do
      :global.trans({__MODULE__.DirectoryMove, self()}, fn ->
        current = get_source!(source.id)

        if current.archived_at == archived_at and is_nil(current.marked_for_deletion_at) do
          current
          |> Ecto.Changeset.change(
            archived_at: nil,
            enabled: true,
            download_media: false,
            removed_at: nil,
            removed_reason: nil
          )
          |> commit_and_handle_tasks([])
        else
          {:error, :source_changed}
        end
      end)
    else
      _ -> {:error, :archived_channel_unavailable}
    end
  end

  def activate_archived_channel(%Source{}), do: {:error, :not_archived}

  defp archive_jobs_running?(source) do
    active_source_jobs?(source) or
      Repo.exists?(
        from job in Oban.Job,
          where: job.state == "executing",
          where:
            job.worker in [
              "Pinchflat.Downloading.MediaRetentionWorker",
              "Pinchflat.MediaWatch.ObservationWorker"
            ]
      )
  end

  defp put_default_cookie_behaviour(attrs) when is_map(attrs) do
    if Map.get(attrs, :cookie_behaviour) in [nil, ""] and
         Map.get(attrs, "cookie_behaviour") in [nil, ""] do
      key = if Enum.any?(Map.keys(attrs), &is_binary/1), do: "cookie_behaviour", else: :cookie_behaviour
      Map.put(attrs, key, Settings.default_cookie_behaviour())
    else
      attrs
    end
  end

  defp put_default_cookie_behaviour(attrs), do: attrs

  @doc """
  Enriches attrs for the New Source form using metadata from `original_url`.

  Fills a missing `custom_name` and sets `source_type` when it is still
  `:automatic` and yt-dlp inspection succeeds. Does not add changeset errors; returns attrs
  unchanged when the URL is absent, enrichment is not needed, or lookup fails.

  ## Options

    * `:cookie_behaviour` — used to decide whether authenticated cookies are
      sent to yt-dlp (same as create/update URL inspection)

  """
  @spec enrich_new_source_attrs_from_url(map(), keyword()) :: map()
  def enrich_new_source_attrs_from_url(attrs, opts \\ []) when is_map(attrs) do
    original_url = prefill_string(attrs["original_url"])

    if is_binary(original_url) and should_enrich_new_source_from_url?(attrs) do
      cookie_behaviour = Keyword.get(opts, :cookie_behaviour, :disabled)
      source_type = enrichment_lookup_source_type(attrs)
      original_url = Source.normalize_playlist_watch_url(original_url, source_type)
      should_use_cookies = cookie_behaviour == :all_operations and cookie_file_configured?()
      watch_later? = watch_later_source?(original_url, source_type)

      if watch_later? and not should_use_cookies do
        attrs
      else
        command_opts =
          DownloadOptionBuilder.player_client_options(nil) ++ Pinchflat.YtDlp.PoTokenProvider.options()

        addl_opts = [use_cookies: should_use_cookies, skip_sleep_interval: true, source_type: source_type]

        case MediaCollection.get_source_details(original_url, command_opts, addl_opts) do
          {:ok, source_details} ->
            apply_new_source_url_enrichment(attrs, source_details)

          _ ->
            attrs
        end
      end
    else
      attrs
    end
  end

  @doc false
  def should_enrich_new_source_from_url?(attrs) when is_map(attrs) do
    original_url = prefill_string(attrs["original_url"])

    is_binary(original_url) and
      (blank_prefill_string?(attrs["custom_name"]) or automatic_prefill_source_type?(attrs["source_type"]))
  end

  @doc """
  Updates a source. May attempt to pull additional source details from the
  original_url (if changed). May attempt to start indexing the source's
  media if the indexing frequency has been changed.

  Existing indexing tasks will be cancelled if the indexing frequency has been
  changed (logic in `SlowIndexingHelpers.kickoff_indexing_task`)

  Runs an initial `change_source` check to ensure most of the source is valid
  before making an expensive API call. Runs it through `Repo.update` even
  though we know it's going to fail so it picks up any addl. database errors
  and fulfills our return contract.

  You can pass options to control the behavior of the function:
    - `run_post_commit_tasks` (default: true) - If false, the function will not
      enqueue any tasks in `commit_and_handle_tasks`.

  Returns {:ok, %Source{}} | {:error, %Ecto.Changeset{}}
  """
  def update_source(%Source{} = source, attrs, opts \\ []) do
    attrs = maybe_apply_automated_metadata_locks(source, attrs, opts)

    case change_source(source, attrs, :initial) do
      %Ecto.Changeset{valid?: true} ->
        source
        |> maybe_change_source_from_url(attrs)
        |> maybe_disable_recurring_indexing_for_single_video()
        |> maybe_change_source_directory_paths()
        |> commit_and_handle_tasks(opts)

      changeset ->
        Repo.update(changeset)
    end
  end

  @doc """
  Builds a preview for the filesystem move caused by changing a source's download subdirectory.

  Returns {:ok, map() | nil} | {:error, %Ecto.Changeset{}}
  """
  def preview_source_directory_move(%Source{} = source, attrs) do
    case change_source(source, attrs, :initial) do
      %Ecto.Changeset{valid?: true} = changeset ->
        case source_directory_move_plan(changeset) do
          %{error: reason} -> {:error, directory_move_error(changeset, reason)}
          plan -> {:ok, plan}
        end

      changeset ->
        {:error, changeset}
    end
  end

  @doc """
  Deletes a source, its media items, and its associated tasks (of any state).
  Can optionally delete the source's media files. The deletion is recorded in
  the deletion history with `opts[:reason]` (default `:user`).

  Returns {:ok, %Source{}} | {:error, %Ecto.Changeset{}}
  """
  def delete_source(%Source{} = source, opts \\ []) do
    delete_files = Keyword.get(opts, :delete_files, false)

    items =
      MediaQuery.new()
      |> where(^MediaQuery.for_source(source))
      |> Repo.all()

    # A per-item error must not be followed by the source FK cascade, and a
    # keep-files delete must not strand a watched artifact without a tombstone.
    result =
      with false <- Enum.any?(items, &(MediaWatch.watched?(&1.id) or Media.pending_first_artifact?(&1))),
           existing_paths = existing_media_paths(items, delete_files),
           playlist_directory = if(delete_files, do: PlaylistFiles.directory_for(source, existing_paths)),
           :ok <- delete_source_items(items, delete_files) do
        Tasks.delete_tasks_for(source)
        if delete_files, do: delete_source_files(source, playlist_directory)
        delete_internal_metadata_files(source)

        case Repo.delete(source) do
          {:ok, _deleted_source} = result ->
            CustomPoster.delete_owned_file(source)
            removed_count = Enum.count(existing_paths, &(not File.exists?(&1)))

            DeletionHistory.record_source_deletion(
              source,
              length(items),
              Keyword.put(opts, :media_files_removed, removed_count)
            )

            result

          error ->
            error
        end
      else
        true -> {:error, :watch_tombstone_required}
        {:error, reason} -> {:error, reason}
      end

    if match?({:error, reason} when reason in [:watch_hold, :watch_tombstone_required], result) do
      clear_deletion_mark(source.id)
    end

    result
  end

  @doc """
  Clears `marked_for_deletion_at` for a source so it becomes visible and
  deletable again after a deletion failure.

  Returns :ok
  """
  def clear_deletion_mark(source_id) do
    Repo.update_all(from(s in Source, where: s.id == ^source_id), set: [marked_for_deletion_at: nil])
    :ok
  end

  defp existing_media_paths(_items, false), do: []

  defp existing_media_paths(items, true) do
    items
    |> Enum.map(& &1.media_filepath)
    |> Enum.uniq()
    |> Enum.filter(&(is_binary(&1) and File.regular?(&1)))
  end

  defp delete_source_items(items, delete_files) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case Media.delete_media_item(item, delete_files: delete_files) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking source changes.
  """
  def change_source(%Source{} = source, attrs \\ %{}, validation_stage \\ :pre_insert) do
    Source.changeset(source, attrs, validation_stage)
  end

  @doc """
  Removes source metadata fields protected by their lock flags when an
  automated metadata refresh is being applied.

  User-initiated changes are not filtered by this function unless the caller
  explicitly opts into the automated refresh contract in `update_source/3`.

  Returns a map with locked automated fields removed.
  """
  def apply_automated_metadata_locks(%Source{} = source, attrs) when is_map(attrs) do
    Enum.reduce(@automated_metadata_lock_fields, attrs, fn {field, lock_field}, filtered_attrs ->
      if Map.get(source, lock_field, false) do
        filtered_attrs
        |> Map.delete(field)
        |> Map.delete(Atom.to_string(field))
      else
        filtered_attrs
      end
    end)
  end

  @doc """
  Applies manual playlist selection to a source.

  Selected media items will have `prevent_download: false`. All others will be
  marked `prevent_download: true`. If `enable_downloads` is true, the source is
  switched to downloading mode and only the selected pending items are enqueued.
  """
  def apply_media_selection(%Source{} = source, selected_media_item_ids, opts \\ []) do
    enable_downloads = Keyword.get(opts, :enable_downloads, false)
    selected_ids = normalize_media_item_ids(selected_media_item_ids)

    multi =
      Ecto.Multi.new()
      |> Ecto.Multi.update_all(:exclude_unselected, media_items_for_source_query(source),
        set: [prevent_download: true, download_prevented_reason: :manual]
      )
      |> maybe_include_selected_items(source, selected_ids)
      |> maybe_enable_source_downloads(source, enable_downloads)

    case Repo.transaction(multi) do
      {:ok, _changes} ->
        source = Repo.reload!(source)

        if enable_downloads do
          source
          |> Media.list_pending_media_items_for_ids(selected_ids)
          |> Enum.each(&MediaDownloadWorker.kickoff_with_task/1)
        end

        {:ok, source}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  @doc """
  Restores a manually-selected playlist source to normal automatic downloads.

  This switches the source back to `selection_mode: :all`, enables downloads,
  and clears any existing `prevent_download` flags for the source's media items.

  Returns {:ok, %Source{}} | {:error, %Ecto.Changeset{}}
  """
  def restore_automatic_downloads(%Source{} = source) do
    multi =
      Ecto.Multi.new()
      |> Ecto.Multi.update(:source, change_source(source, %{selection_mode: :all, download_media: true}, :initial))
      |> Ecto.Multi.update_all(:restore_media_items, media_items_for_source_query(source),
        set: [prevent_download: false, download_prevented_reason: nil]
      )

    case Repo.transaction(multi) do
      {:ok, _changes} ->
        source = Repo.reload!(source)

        if source.enabled do
          DownloadingHelpers.enqueue_pending_download_tasks(source)
        end

        {:ok, source}

      {:error, :source, %Ecto.Changeset{} = changeset, _changes} ->
        {:error, changeset}
    end
  end

  # NOTE: When operating in the ideal path, this effectively adds an API call
  # to the source creation/update process. Should be used only when needed.
  defp maybe_change_source_from_url(%Source{} = source, attrs) do
    case change_source(source, attrs) do
      %Ecto.Changeset{changes: %{original_url: _}} = changeset ->
        add_source_details_to_changeset(source, changeset)

      changeset ->
        changeset
    end
  end

  defp delete_source_files(source, playlist_directory) do
    mapped_struct = Map.from_struct(source)

    Source.filepath_attributes()
    |> Enum.map(fn field -> mapped_struct[field] end)
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&FileReferences.shared?(&1, source_id: source.id))
    |> Enum.each(&FilesystemUtils.delete_file_and_remove_empty_directories/1)

    PlaylistFiles.delete_marked_files(source, playlist_directory)
  end

  defp delete_internal_metadata_files(source) do
    PlaylistCheckCache.delete(source)

    metadata = Repo.preload(source, :metadata).metadata || %SourceMetadata{}
    mapped_struct = Map.from_struct(metadata)

    SourceMetadata.filepath_attributes()
    |> Enum.map(fn field -> mapped_struct[field] end)
    |> Enum.filter(&is_binary/1)
    |> Enum.each(&FilesystemUtils.delete_file_and_remove_empty_directories/1)
  end

  defp apply_new_source_url_enrichment(attrs, source_details) do
    detected_type = detected_source_type(source_details)

    attrs
    |> maybe_put_enriched_custom_name(source_details, detected_type)
    |> maybe_put_enriched_source_type(detected_type)
  end

  defp maybe_put_enriched_custom_name(attrs, _source_details, detected_type) when detected_type == :unknown, do: attrs

  defp maybe_put_enriched_custom_name(attrs, source_details, detected_type) do
    if blank_prefill_string?(attrs["custom_name"]) do
      case enrichment_suggested_custom_name(source_details, detected_type) do
        name when is_binary(name) and name != "" -> Map.put(attrs, "custom_name", name)
        _ -> attrs
      end
    else
      attrs
    end
  end

  defp maybe_put_enriched_source_type(attrs, detected_type)
       when detected_type in [:channel, :playlist, :video] do
    if automatic_prefill_source_type?(attrs["source_type"]) do
      Map.put(attrs, "source_type", detected_type)
    else
      attrs
    end
  end

  defp maybe_put_enriched_source_type(attrs, _detected_type), do: attrs

  defp enrichment_suggested_custom_name(source_details, :video) do
    Map.get(source_details, :video_title)
  end

  defp enrichment_suggested_custom_name(source_details, :channel) do
    Map.get(source_details, :channel_name)
  end

  defp enrichment_suggested_custom_name(source_details, :playlist) do
    channel = Map.get(source_details, :channel_name)
    playlist = Map.get(source_details, :playlist_name)

    cond do
      is_binary(channel) and channel != "" and is_binary(playlist) and playlist != "" and channel != playlist ->
        "#{channel} | #{playlist}"

      is_binary(playlist) and playlist != "" ->
        playlist

      is_binary(channel) and channel != "" ->
        channel

      true ->
        nil
    end
  end

  defp enrichment_suggested_custom_name(_source_details, _), do: nil

  defp enrichment_lookup_source_type(attrs) do
    case attrs["source_type"] do
      type when type in [:automatic, :channel, :playlist, :video] -> type
      "automatic" -> :automatic
      "channel" -> :channel
      "playlist" -> :playlist
      "video" -> :video
      _ -> :automatic
    end
  end

  defp prefill_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp prefill_string(_), do: nil

  defp blank_prefill_string?(value), do: is_nil(prefill_string(value))

  defp automatic_prefill_source_type?(nil), do: true
  defp automatic_prefill_source_type?(:automatic), do: true
  defp automatic_prefill_source_type?("automatic"), do: true
  defp automatic_prefill_source_type?(_), do: false

  defp add_source_details_to_changeset(source, changeset) do
    original_url = changeset.changes.original_url
    source_type = Ecto.Changeset.get_field(changeset, :source_type, :automatic)
    should_use_cookies = Ecto.Changeset.get_field(changeset, :cookie_behaviour) == :all_operations
    # Skipping sleep interval since this is UI blocking and we want to keep this as fast as possible
    command_opts =
      DownloadOptionBuilder.player_client_options(Ecto.Changeset.get_field(changeset, :player_client)) ++
        Pinchflat.YtDlp.PoTokenProvider.options()

    addl_opts = [use_cookies: should_use_cookies, skip_sleep_interval: true]

    watch_later? = watch_later_source?(original_url, source_type)

    result =
      if watch_later? and not (should_use_cookies and cookie_file_configured?()) do
        {:error, :watch_later_cookies_required}
      else
        MediaCollection.get_source_details(
          original_url,
          command_opts,
          Keyword.put(addl_opts, :source_type, source_type)
        )
      end

    case result do
      {:ok, source_details} ->
        add_source_details_by_collection_type(source, changeset, source_details)

      err ->
        Ecto.Changeset.add_error(
          changeset,
          :original_url,
          source_details_error_message(source_type, err, watch_later?),
          error: source_details_error(err)
        )
    end
  end

  defp add_source_details_by_collection_type(source, changeset, source_details) do
    %Ecto.Changeset{changes: changes} = changeset
    source_type = Ecto.Changeset.get_field(changeset, :source_type, :automatic)
    detected_type = detected_source_type(source_details)

    cond do
      detected_type == :unknown ->
        Ecto.Changeset.add_error(
          changeset,
          :original_url,
          "could not determine whether this URL is a channel, playlist, or video; choose Automatic or check the URL"
        )

      source_type != :automatic and source_type != detected_type ->
        Ecto.Changeset.add_error(changeset, :original_url, source_type_mismatch_message(source_type, detected_type))

      true ->
        add_detected_source_details(source, changeset, source_details, changes, detected_type)
    end
  end

  defp add_detected_source_details(source, _changeset, source_details, changes, :video) do
    collection_changes = %{
      collection_type: :video,
      collection_id: source_details.video_id,
      collection_name: source_details.video_title,
      owner_channel_id: source_details.channel_id
    }

    change_source(source, Map.merge(changes, collection_changes))
  end

  defp add_detected_source_details(source, _changeset, source_details, changes, :channel) do
    collection_changes = %{
      collection_type: :channel,
      collection_id: source_details.channel_id,
      collection_name: source_details.channel_name,
      owner_channel_id: source_details.channel_id
    }

    change_source(source, Map.merge(changes, collection_changes))
  end

  defp add_detected_source_details(source, _changeset, source_details, changes, :playlist) do
    collection_changes = %{
      collection_type: :playlist,
      collection_id: source_details.playlist_id,
      collection_name: source_details.playlist_name,
      owner_channel_id: source_details.channel_id
    }

    change_source(source, Map.merge(changes, collection_changes))
  end

  defp detected_source_type(%{detected_type: detected_type}), do: detected_type

  defp detected_source_type(%{source_type: :video}), do: :video

  defp detected_source_type(%{playlist_id: playlist_id, channel_id: channel_id})
       when is_binary(channel_id) and channel_id == playlist_id,
       do: :channel

  defp detected_source_type(%{playlist_id: playlist_id}) when is_binary(playlist_id), do: :playlist
  defp detected_source_type(_source_details), do: :unknown

  defp source_type_mismatch_message(expected, detected) do
    "the selected source type is #{source_type_label(expected)}, but this URL resolves to a " <>
      "#{source_type_label(detected)}; choose #{source_type_label(detected)} or Automatic"
  end

  defp watch_later_source?(url, source_type) do
    collection? = source_type != :video and not (source_type == :automatic and Source.youtube_video_url?(url))
    collection? and URI.decode_query(URI.parse(url).query || "")["list"] == "WL"
  end

  defp source_details_error_message(_source_type, {:error, :watch_later_cookies_required}, _watch_later?) do
    "Watch Later is private. Upload cookies from the YouTube account that owns it and set Cookie Behaviour to All Operations."
  end

  defp source_details_error_message(_source_type, _error, true) do
    "Could not inspect Watch Later. Check that the playlist opens in the owning YouTube account, refresh the cookies, and keep Cookie Behaviour set to All Operations. If the playlist is empty, add a video and try again."
  end

  defp source_details_error_message(source_type, _error, false), do: source_details_error_message(source_type)

  defp source_details_error_message(:automatic), do: "could not fetch source details from URL"

  defp source_details_error_message(source_type) do
    "could not inspect this URL as a #{source_type_label(source_type)}; check the URL or choose Automatic"
  end

  defp source_details_error({:error, error_msg, _status_code}), do: error_msg
  defp source_details_error({:error, error_msg}), do: error_msg
  defp source_details_error(error), do: error

  defp source_type_label(:automatic), do: "Automatic"
  defp source_type_label(:channel), do: "Channel"
  defp source_type_label(:playlist), do: "Playlist"
  defp source_type_label(:video), do: "Video"

  defp maybe_change_source_directory_paths(
         %{
           data: %{__meta__: %{state: :loaded}, series_directory: old_series_directory},
           changes: changes
         } = changeset
       )
       when is_binary(old_series_directory) and is_map_key(changes, :download_subdirectory) do
    new_series_directory = source_directory_for(changes.download_subdirectory)

    if same_path?(old_series_directory, new_series_directory) do
      changeset
    else
      changeset
      |> Ecto.Changeset.put_change(:series_directory, new_series_directory)
      |> maybe_relocate_source_filepath_attrs(old_series_directory, new_series_directory)
    end
  end

  defp maybe_change_source_directory_paths(changeset), do: changeset

  defp source_directory_move_plan(%{data: %{series_directory: old}, changes: changes})
       when is_binary(old) and is_map_key(changes, :download_subdirectory) do
    new = source_directory_for(changes.download_subdirectory)

    if same_path?(old, new) do
      nil
    else
      root = Path.expand(Application.fetch_env!(:pinchflat, :media_directory))

      result =
        cond do
          not path_under_directory?(Path.expand(old), root) -> {:error, :outside_root}
          protected_source_directory?(old, new) -> {:error, :protected_directory}
          true -> DirectoryMove.preview(old, new)
        end

      case result do
        {:ok, plan} -> plan
        {:error, reason} -> %{error: reason}
      end
    end
  end

  defp source_directory_move_plan(_changeset), do: nil

  defp protected_source_directory?(old, new) do
    Enum.any?([:metadata_directory, :extras_directory, :tmpfile_directory, :download_staging_directory], fn key ->
      case Application.get_env(:pinchflat, key) do
        root when is_binary(root) ->
          Enum.any?([old, new], &(path_under_directory?(root, &1) or path_under_directory?(&1, root)))

        _ ->
          false
      end
    end)
  end

  defp directory_move_error(changeset, reason) do
    message =
      case reason do
        :symlink -> "cannot move a folder containing symbolic links; remove the links or move the files manually"
        :entry_limit -> "folder is too large for a safe automatic move; move the files manually"
        :depth_limit -> "folder nesting is too deep for a safe automatic move"
        :scan_timeout -> "storage did not respond in time; check the mount and try again"
        :enoent -> "current folder is missing; check the storage mount before moving files"
        :eacces -> "cannot read the folder; check storage permissions"
        :nested_destination -> "destination cannot be inside the current folder"
        :missing_files -> "tracked files are missing; reconnect storage before moving the folder"
        :recovery_required -> "a previous folder move needs recovery; restart and check the application logs"
        :busy -> "downloads or indexing are running for this source; wait before moving its folder"
        :protected_directory -> "folder overlaps application metadata or staging storage; move it manually"
        :shared_destination -> "destination folder is already owned by another source"
        :shared_files -> "files in this folder are also referenced by another source"
        :eexist -> "cannot move files because the destination already contains files with the same names"
        _ -> "folder move could not be completed safely; check the storage and try again"
      end

    changeset |> Ecto.Changeset.add_error(:download_subdirectory, message) |> Map.put(:action, :update)
  end

  defp source_directory_for(nil), do: Application.get_env(:pinchflat, :media_directory)

  defp source_directory_for(subdirectory),
    do: Path.join(Application.get_env(:pinchflat, :media_directory), subdirectory)

  defp maybe_relocate_source_filepath_attrs(changeset, old_directory, new_directory) do
    Source.filepath_attributes()
    |> Enum.reject(&Map.has_key?(changeset.changes, &1))
    |> Enum.reduce(changeset, fn field, acc ->
      value = Map.get(acc.data, field)

      case relocate_filepath(value, old_directory, new_directory) do
        ^value -> acc
        relocated_value -> Ecto.Changeset.put_change(acc, field, relocated_value)
      end
    end)
  end

  defp maybe_enable_manual_selection(changeset, opts) do
    if Keyword.get(opts, :delay_automatic_download, false) &&
         Ecto.Changeset.get_field(changeset, :collection_type) == :playlist do
      changeset
      |> Ecto.Changeset.put_change(:selection_mode, :manual)
      |> Ecto.Changeset.put_change(:download_media, false)
    else
      changeset
    end
  end

  defp maybe_disable_recurring_indexing_for_single_video(changeset) do
    if Ecto.Changeset.get_field(changeset, :collection_type) == :video do
      changeset
      |> Ecto.Changeset.put_change(:fast_index, false)
      |> Ecto.Changeset.put_change(:index_frequency_minutes, 0)
    else
      changeset
    end
  end

  defp commit_and_handle_tasks(%{valid?: true} = changeset, opts) do
    case source_directory_move_plan(changeset) do
      nil -> commit_without_move(changeset, opts)
      %{error: reason} -> {:error, directory_move_error(changeset, reason)}
      %{conflicts: [_ | _]} -> {:error, directory_move_error(changeset, :eexist)}
      plan -> commit_directory_move(changeset, plan, opts)
    end
  end

  defp commit_and_handle_tasks(changeset, opts), do: commit_without_move(changeset, opts)

  defp commit_without_move(changeset, opts) do
    run_post_commit_tasks = Keyword.get(opts, :run_post_commit_tasks, true)
    payload = ScopedYtDlpOptions.payload(opts)
    prior = options_prior(changeset, payload)

    {result, created_id} = transaction_with_source_options(changeset, opts, payload)

    case result do
      {:ok, %Source{} = source} ->
        log_source_created(changeset, source)

        warnings =
          if run_post_commit_tasks do
            schedule_after_commit(changeset, source, opts)
          else
            []
          end

        if warnings == [], do: {:ok, source}, else: {:ok, source, warnings}

      {:error, {:changeset, %Ecto.Changeset{} = error_changeset}} ->
        {:error, error_changeset}

      {:error, {:yt_dlp_options, reason}} ->
        restore_source_options(changeset, created_id, prior, payload)
        {:error, %{changeset | action: source_changeset_action(changeset)}, reason}

      {:error, reason} ->
        restore_source_options(changeset, created_id, prior, payload)
        {:error, reason}
    end
  end

  defp transaction_with_source_options(changeset, opts, payload) do
    key = {__MODULE__, :source_options_id}
    Process.delete(key)
    expected = ScopedYtDlpOptions.expected_version(opts, default_options_version(changeset))

    result =
      Repo.transaction(fn ->
        case Repo.insert_or_update(changeset) do
          {:ok, %Source{} = source} ->
            Process.put(key, source.id)

            if source_identity_changed?(changeset) do
              PendingMediaItemOptions.supersede_for_source(source)
            end

            case ScopedYtDlpOptions.save(payload, :source, source.id, expected) do
              :ok -> source
              {:error, reason} -> Repo.rollback({:yt_dlp_options, reason})
            end

          {:error, error_changeset} ->
            Repo.rollback({:changeset, error_changeset})
        end
      end)

    {result, Process.delete(key)}
  end

  defp options_prior(%{data: %{__meta__: %{state: :built}}}, _payload), do: :missing
  defp options_prior(_changeset, :absent), do: :missing
  defp options_prior(changeset, _payload), do: ScopedYtDlpOptions.prior(:source, changeset.data.id)

  defp default_options_version(%{data: %{__meta__: %{state: :built}}}), do: :missing
  defp default_options_version(_changeset), do: :any

  defp source_identity_changed?(%{changes: changes}) do
    Enum.any?([:collection_type, :collection_id, :original_url, :media_profile_id], &Map.has_key?(changes, &1))
  end

  defp source_changeset_action(%{data: %{__meta__: %{state: :built}}}), do: :insert
  defp source_changeset_action(_changeset), do: :update

  defp restore_source_options(changeset, created_id, prior, payload) do
    source_id = changeset.data.id || created_id

    if is_integer(source_id) do
      ScopedYtDlpOptions.restore(:source, source_id, prior, payload)
    else
      :ok
    end
  end

  defp schedule_after_commit(changeset, source, opts) do
    results = [
      unless(Source.archived?(source), do: maybe_handle_media_tasks(changeset, source)),
      unless(Source.archived?(source), do: maybe_run_indexing_task(changeset, source)),
      unless(Source.archived?(source), do: maybe_run_metadata_storage_task(changeset, source)),
      maybe_sync_playlist_files(changeset, source)
    ]

    warnings =
      results
      |> Enum.flat_map(fn
        :ok -> []
        {:error, _reason} -> [:task_scheduling_failed]
        {:error, _reason, _detail} -> [:task_scheduling_failed]
        _ -> []
      end)
      |> Enum.uniq()

    if Keyword.get(opts, :report_task_warnings, false), do: warnings, else: []
  end

  defp commit_directory_move(changeset, plan, opts) do
    payload = ScopedYtDlpOptions.payload(opts)
    prior = options_prior(changeset, payload)

    # ponytail: serialize folder moves while sharing a queue pause; per-source reservations if needed.
    result =
      :global.trans({__MODULE__.DirectoryMove, self()}, fn ->
        case with_move_queues_paused(fn ->
               do_commit_directory_move(changeset, plan, opts, payload, prior)
             end) do
          {:error, :queues_not_paused} -> {:error, directory_move_error(changeset, :queues_not_paused)}
          result -> result
        end
      end)

    case result do
      {:error, {:yt_dlp_options, reason}} ->
        ScopedYtDlpOptions.restore(:source, changeset.data.id, prior, payload)
        {:error, %{changeset | action: :update}, reason}

      {:error, {:changeset, %Ecto.Changeset{} = error}} ->
        {:error, error}

      {:error, %Ecto.Changeset{} = error} ->
        {:error, error}

      {:error, reason} ->
        ScopedYtDlpOptions.restore(:source, changeset.data.id, prior, payload)
        {:error, directory_move_error(changeset, reason)}

      {:ok, %Source{} = source} ->
        if Keyword.get(opts, :run_post_commit_tasks, true) do
          maybe_sync_playlist_files(changeset, source)
        end

        {:ok, source}

      result ->
        result
    end
  end

  defp with_move_queues_paused(callback) do
    queues = Pinchflat.Diagnostics.QueueDiagnostics.queue_names()

    active =
      Enum.filter(queues, fn queue ->
        case Oban.check_queue(queue: queue) do
          %{paused: false} -> true
          _ -> false
        end
      end)

    Enum.each(active, &Oban.pause_queue(queue: &1))

    try do
      if await_paused(active, 50), do: callback.(), else: {:error, :queues_not_paused}
    after
      Enum.each(active, &Oban.resume_queue(queue: &1))
    end
  end

  defp await_paused([], _attempts), do: true
  defp await_paused(_queues, 0), do: false

  defp await_paused(queues, attempts) do
    if Enum.all?(queues, &match?(%{paused: true}, Oban.check_queue(queue: &1))) do
      true
    else
      Process.sleep(20)
      await_paused(queues, attempts - 1)
    end
  end

  defp do_commit_directory_move(changeset, plan, opts, payload, prior) do
    case check_directory_move_blocked(changeset, plan) do
      {:blocked, reason} ->
        {:error, directory_move_error(changeset, reason)}

      :ok ->
        execute_directory_move(changeset, plan, opts, payload)
    end
  rescue
    _error in [
      Postgrex.Error,
      Exqlite.Error,
      DBConnection.ConnectionError,
      Ecto.InvalidChangesetError,
      Ecto.StaleEntryError
    ] ->
      ScopedYtDlpOptions.restore(:source, changeset.data.id, prior, payload)
      {:error, directory_move_error(changeset, :database_error)}
  end

  defp check_directory_move_blocked(changeset, plan) do
    cond do
      active_source_jobs?(changeset.data) -> {:blocked, :busy}
      missing_source_files?(changeset.data, plan.old_directory) -> {:blocked, :missing_files}
      shared_directory_files?(changeset.data, plan.old_directory) -> {:blocked, :shared_files}
      shared_directory_files?(changeset.data, plan.new_directory) -> {:blocked, :shared_destination}
      true -> :ok
    end
  end

  defp execute_directory_move(changeset, plan, opts, payload) do
    expected = ScopedYtDlpOptions.expected_version(opts, :any)

    DirectoryMove.with_moves(
      plan,
      fn ->
        Repo.transaction(fn ->
          apply_directory_move(changeset, plan, opts, payload, expected)
        end)
      end,
      source_id: changeset.data.id
    )
  end

  defp apply_directory_move(changeset, plan, opts, payload, expected) do
    case Repo.update(changeset) do
      {:ok, source} ->
        if source_identity_changed?(changeset) do
          PendingMediaItemOptions.supersede_for_source(source)
        end

        case ScopedYtDlpOptions.save(payload, :source, source.id, expected) do
          :ok ->
            update_media_filepaths_for_source(source, plan.old_directory, plan.new_directory)
            update_metadata_filepaths_for_source(source, plan.old_directory, plan.new_directory)
            run_move_tasks(changeset, source, opts)
            Repo.reload!(source)

          {:error, reason} ->
            Repo.rollback({:yt_dlp_options, reason})
        end

      {:error, error} ->
        Repo.rollback({:changeset, error})
    end
  end

  defp missing_source_files?(source, directory) do
    paths = source |> Map.take(Source.filepath_attributes()) |> Map.values()
    items = Repo.all(from item in MediaItem, where: item.source_id == ^source.id)
    metadata = source_metadata_for(source.id) ++ media_metadata_for(source.id)

    paths =
      paths ++
        Enum.flat_map(metadata, fn record ->
          Map.values(Map.take(record, record.__struct__.filepath_attributes()))
        end)

    paths =
      paths ++
        Enum.flat_map(items, fn item ->
          scalar =
            item
            |> Map.take(MediaItem.filepath_attributes() -- [:subtitle_filepaths, :predicted_media_filepath])
            |> Map.values()

          scalar ++ Enum.flat_map(item.subtitle_filepaths || [], &List.wrap/1)
        end)

    Enum.any?(paths, fn path ->
      is_binary(path) and String.starts_with?(path, directory <> "/") and
        not File.regular?(path)
    end)
  end

  defp active_source_jobs?(source) do
    tracked =
      Repo.exists?(
        from task in Task,
          join: job in Oban.Job,
          on: task.job_id == job.id,
          left_join: item in MediaItem,
          on: task.media_item_id == item.id,
          where: job.state == "executing" and (task.source_id == ^source.id or item.source_id == ^source.id)
      )

    source_workers =
      ~w(Pinchflat.Metadata.SourceMetadataStorageWorker Pinchflat.SlowIndexing.MediaCollectionIndexingWorker Pinchflat.FastIndexing.FastIndexingWorker)

    tracked or
      Enum.any?(
        Repo.all(from job in Oban.Job, where: job.state == "executing", select: {job.worker, job.args}),
        fn {worker, args} ->
          args["source_id"] == source.id or (worker in source_workers and args["id"] == source.id)
        end
      )
  end

  defp run_move_tasks(changeset, source, opts) do
    if Keyword.get(opts, :run_post_commit_tasks, true) do
      maybe_handle_media_tasks(changeset, source)
      maybe_run_indexing_task(changeset, source)
      maybe_run_metadata_storage_task(changeset, source)
    end
  end

  defp shared_directory_files?(source, directory) do
    prefix = Path.expand(directory) <> "/"
    fields = MediaItem.filepath_attributes() -- [:subtitle_filepaths]

    condition =
      Enum.reduce(fields, dynamic(false), fn field, acc ->
        dynamic(
          [item],
          ^acc or fragment("substr(?, 1, ?) = ?", field(item, ^field), ^length(String.codepoints(prefix)), ^prefix)
        )
      end)

    media_shared = Repo.exists?(from item in MediaItem, where: item.source_id != ^source.id, where: ^condition)

    source_condition =
      Enum.reduce(Source.filepath_attributes() ++ [:series_directory], dynamic(false), fn field, acc ->
        dynamic(
          [other],
          ^acc or field(other, ^field) == ^directory or
            fragment("substr(?, 1, ?) = ?", field(other, ^field), ^length(String.codepoints(prefix)), ^prefix)
        )
      end)

    source_shared = Repo.exists?(from other in Source, where: other.id != ^source.id, where: ^source_condition)
    # Subtitle paths are nested arrays. A literal substring check is conservative.
    subtitle_shared =
      if Pinchflat.Database.postgres?() do
        Repo.exists?(
          from item in MediaItem,
            where:
              item.source_id != ^source.id and
                fragment("strpos(CAST(? AS text), ?) > 0", item.subtitle_filepaths, ^prefix)
        )
      else
        Repo.exists?(
          from item in MediaItem,
            where:
              item.source_id != ^source.id and
                fragment("instr(CAST(? AS text), ?) > 0", item.subtitle_filepaths, ^prefix)
        )
      end

    source_metadata_condition = path_prefix_condition(SourceMetadata.filepath_attributes(), prefix)

    source_metadata_shared =
      Repo.exists?(
        from metadata in SourceMetadata, where: metadata.source_id != ^source.id, where: ^source_metadata_condition
      )

    media_metadata_condition = path_prefix_condition(Pinchflat.Metadata.MediaMetadata.filepath_attributes(), prefix)

    media_metadata_shared =
      Repo.exists?(
        from metadata in Pinchflat.Metadata.MediaMetadata,
          join: item in MediaItem,
          on: item.id == metadata.media_item_id,
          where: item.source_id != ^source.id,
          where: ^media_metadata_condition
      )

    media_shared or source_shared or subtitle_shared or source_metadata_shared or media_metadata_shared
  end

  defp path_prefix_condition(fields, prefix) do
    Enum.reduce(fields, dynamic(false), fn field, acc ->
      dynamic(
        [record],
        ^acc or fragment("substr(?, 1, ?) = ?", field(record, ^field), ^length(String.codepoints(prefix)), ^prefix)
      )
    end)
  end

  defp update_media_filepaths_for_source(source, old_directory, new_directory) do
    MediaQuery.new()
    |> where(^MediaQuery.for_source(source))
    |> Repo.all()
    |> Enum.each(fn media_item ->
      attrs =
        MediaItem.filepath_attributes()
        |> Enum.map(fn
          :subtitle_filepaths = field ->
            {field, relocate_subtitle_filepaths(media_item.subtitle_filepaths, old_directory, new_directory)}

          field ->
            {field, relocate_filepath(Map.get(media_item, field), old_directory, new_directory)}
        end)
        |> Enum.reject(fn {field, value} -> value == Map.get(media_item, field) end)
        |> Enum.into(%{})

      if map_size(attrs) > 0 do
        case Media.update_media_item(media_item, attrs) do
          {:ok, _} -> :ok
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end
    end)
  end

  defp update_metadata_filepaths_for_source(source, old, new) do
    records = source_metadata_for(source.id) ++ media_metadata_for(source.id)

    Enum.each(records, fn record ->
      attrs =
        Map.new(record.__struct__.filepath_attributes(), fn field ->
          {field, relocate_filepath(Map.get(record, field), old, new)}
        end)

      record |> Ecto.Changeset.change(attrs) |> Repo.update!()
    end)
  end

  defp source_metadata_for(id), do: Repo.all(from metadata in SourceMetadata, where: metadata.source_id == ^id)

  defp media_metadata_for(id) do
    Repo.all(
      from metadata in Pinchflat.Metadata.MediaMetadata,
        join: item in MediaItem,
        on: item.id == metadata.media_item_id,
        where: item.source_id == ^id
    )
  end

  defp relocate_subtitle_filepaths(subtitle_filepaths, old_directory, new_directory) do
    Enum.map(subtitle_filepaths || [], fn values ->
      Enum.map(List.wrap(values), &relocate_filepath(&1, old_directory, new_directory))
    end)
  end

  defp relocate_filepath(filepath, old_directory, new_directory) when is_binary(filepath) do
    if path_under_directory?(filepath, old_directory) do
      Path.join(new_directory, Path.relative_to(filepath, old_directory))
    else
      filepath
    end
  end

  defp relocate_filepath(filepath, _old_directory, _new_directory), do: filepath

  defp same_path?(path_1, path_2) do
    Path.expand(path_1) == Path.expand(path_2)
  end

  defp path_under_directory?(filepath, directory) do
    expanded_filepath = Path.expand(filepath)
    expanded_directory = Path.expand(directory)

    expanded_filepath == expanded_directory ||
      String.starts_with?(expanded_filepath, expanded_directory <> directory_separator(expanded_directory))
  end

  defp directory_separator(path) do
    if String.contains?(path, "\\"), do: "\\", else: "/"
  end

  # If the source is new (ie: not persisted), do nothing
  defp maybe_handle_media_tasks(%{data: %{__meta__: %{state: state}}}, _source) when state != :loaded do
    :ok
  end

  # If the source is NOT new (ie: updated),
  # enqueue or dequeue media download tasks as necessary.
  defp maybe_handle_media_tasks(changeset, source) do
    current_changes = changeset.changes
    applied_changes = Ecto.Changeset.apply_changes(changeset)

    if availability_policy_changed?(current_changes) do
      DownloadingHelpers.reconcile_availability_policy(source)
    else
      # We need both current_changes and applied_changes to determine
      # the course of action to take. For example, we only care if a source is supposed
      # to be `enabled` or not - we don't care if that information comes from the
      # current changes or if that's how it already was in the database.
      # Rephrased, we're essentially using it in place of `get_field/2`
      case {current_changes, applied_changes} do
        {%{download_media: true}, %{enabled: true}} ->
          DownloadingHelpers.enqueue_pending_download_tasks(source)

        {%{enabled: true}, %{download_media: true}} ->
          DownloadingHelpers.enqueue_pending_download_tasks(source)

        {%{download_media: false}, _} ->
          DownloadingHelpers.dequeue_pending_download_tasks(source)

        {%{enabled: false}, _} ->
          DownloadingHelpers.dequeue_pending_download_tasks(source)

        {%{excluded_playlist_ids: []}, %{enabled: true, download_media: true}} ->
          DownloadingHelpers.enqueue_pending_download_tasks(source)

        # A relaxed or cleared cutoff or filter can make indexed media eligible again.
        {changes, %{enabled: true, download_media: true}}
        when is_map_key(changes, :download_cutoff_date) or is_map_key(changes, :download_cutoff_days) or
               is_map_key(changes, :title_filter_regex) or is_map_key(changes, :description_filter_regex) or
               is_map_key(changes, :text_filter_operator) or is_map_key(changes, :match_description_hashtags) or
               is_map_key(changes, :min_duration_seconds) or
               is_map_key(changes, :max_duration_seconds) ->
          DownloadingHelpers.enqueue_pending_download_tasks(source)

        _ ->
          nil
      end
    end

    :ok
  end

  defp maybe_sync_playlist_files(
         %{data: %{__meta__: %{state: :loaded}}, changes: changes},
         %Source{collection_type: type} = source
       )
       when type in [:channel, :playlist] do
    if Enum.any?(@playlist_file_sync_fields, &Map.has_key?(changes, &1)) do
      _ = PlaylistFiles.sync(source)
    end

    :ok
  end

  defp maybe_sync_playlist_files(_changeset, _source), do: :ok

  defp maybe_apply_automated_metadata_locks(source, attrs, opts) do
    if Keyword.get(opts, :automated_metadata_refresh, false) do
      apply_automated_metadata_locks(source, attrs)
    else
      attrs
    end
  end

  defp availability_policy_changed?(changes) do
    Map.has_key?(changes, :download_public_media) || Map.has_key?(changes, :download_members_only_media)
  end

  defp maybe_run_indexing_task(changeset, source) do
    case changeset.data do
      # If the changeset is new (not persisted), attempt indexing no matter what
      %{__meta__: %{state: :built}} ->
        with :ok <- normalize_task_result(SlowIndexingHelpers.kickoff_indexing_task(source)) do
          maybe_kickoff_fast_indexing(changeset, source)
        end

      # If the record has been persisted, only run indexing if the
      # indexing frequency has been changed and is now greater than 0
      %{__meta__: %{state: :loaded}} ->
        maybe_update_slow_indexing_task(changeset, source)
        maybe_update_fast_indexing_task(changeset, source)
        :ok
    end
  end

  defp maybe_kickoff_fast_indexing(changeset, source) do
    if Ecto.Changeset.get_field(changeset, :fast_index) do
      source
      |> FastIndexingHelpers.kickoff_indexing_task()
      |> normalize_task_result()
    else
      :ok
    end
  end

  defp normalize_task_result({:ok, _task}), do: :ok
  defp normalize_task_result({:error, :duplicate_job}), do: :ok
  defp normalize_task_result({:error, reason}), do: {:error, reason}
  defp normalize_task_result(:ok), do: :ok
  defp normalize_task_result(other), do: {:error, other}

  defp maybe_run_metadata_storage_task(changeset, source) do
    case {changeset.data, changeset.changes} do
      # If the changeset is new (not persisted), fetch metadata no matter what
      {%{__meta__: %{state: :built}}, _} ->
        source
        |> SourceMetadataStorageWorker.kickoff_with_task()
        |> normalize_task_result()

      # If the record has been persisted, only fetch metadata if the
      # original_url has changed
      {_, %{original_url: _}} ->
        source
        |> SourceMetadataStorageWorker.kickoff_with_task()
        |> normalize_task_result()

      # If the media_profile_id has changed, re-fetch metadata to potentially
      # download source images if the new profile has download_source_images enabled
      {_, %{media_profile_id: _}} ->
        source
        |> SourceMetadataStorageWorker.kickoff_with_task()
        |> normalize_task_result()

      _ ->
        :ok
    end
  end

  defp maybe_update_slow_indexing_task(changeset, source) do
    # See comment in `maybe_handle_media_tasks` as to why we need these
    current_changes = changeset.changes
    applied_changes = Ecto.Changeset.apply_changes(changeset)

    case {current_changes, applied_changes} do
      {%{playlist_exclusions_synced: false}, %{enabled: true}} ->
        SlowIndexingHelpers.kickoff_indexing_task(source, %{force: true})

      {%{enabled: true}, %{playlist_exclusions_synced: false}} ->
        SlowIndexingHelpers.kickoff_indexing_task(source, %{force: true})

      # Widening the index cutoff further into the past means videos that were
      # previously out of range are now in range, so we need to re-crawl. This
      # must be a *forced* index: a normal scheduled index builds a
      # `--break-on-existing` download archive that would halt at the first known
      # video and never reach the newly-in-range older ones (see
      # `SlowIndexingHelpers.build_download_archive_options/3`). Narrowing the
      # cutoff needs no action since those items are already indexed.
      {%{index_cutoff_date: _}, %{enabled: true, index_frequency_minutes: mins}}
      when mins > 0 ->
        if index_cutoff_widened?(changeset) do
          SlowIndexingHelpers.kickoff_indexing_task(source, %{force: true})
        else
          :ok
        end

      {%{index_frequency_minutes: mins}, %{enabled: true}} when mins > 0 ->
        SlowIndexingHelpers.kickoff_indexing_task(source)

      {%{enabled: true}, %{index_frequency_minutes: mins}} when mins > 0 ->
        SlowIndexingHelpers.kickoff_indexing_task(source)

      {%{index_frequency_minutes: _}, _} ->
        SlowIndexingHelpers.delete_indexing_tasks(source, include_executing: true)

      {%{enabled: false}, _} ->
        SlowIndexingHelpers.delete_indexing_tasks(source, include_executing: true)

      _ ->
        :ok
    end
  end

  # A cutoff is "widened" when the new date reaches further into the past than
  # the old one (or is removed entirely, making indexing unbounded). Removing a
  # cutoff (-> nil) always widens; adding one to a previously unbounded source
  # (nil -> date) only narrows and needs no re-index.
  defp index_cutoff_widened?(changeset) do
    old_cutoff = changeset.data.index_cutoff_date
    new_cutoff = Ecto.Changeset.get_field(changeset, :index_cutoff_date)

    case {old_cutoff, new_cutoff} do
      {_, nil} -> not is_nil(old_cutoff)
      {nil, _} -> false
      {old, new} -> Date.compare(new, old) == :lt
    end
  end

  defp maybe_update_fast_indexing_task(changeset, source) do
    # See comment in `maybe_handle_media_tasks` as to why we need these
    current_changes = changeset.changes
    applied_changes = Ecto.Changeset.apply_changes(changeset)

    # This technically could be simplified since `maybe_update_slow_indexing_task`
    # has some overlap re: deleting pending tasks, but I'm keeping it separate
    # for clarity and explicitness.
    case {current_changes, applied_changes} do
      {%{fast_index: true}, %{enabled: true}} ->
        FastIndexingHelpers.kickoff_indexing_task(source)

      {%{enabled: true}, %{fast_index: true}} ->
        FastIndexingHelpers.kickoff_indexing_task(source)

      {%{fast_index_frequency_minutes: _}, %{enabled: true, fast_index: true}} ->
        FastIndexingHelpers.kickoff_indexing_task(source)

      {%{fast_index: false}, _} ->
        Tasks.delete_pending_tasks_for(source, "FastIndexingWorker", include_executing: true)

      {%{enabled: false}, _} ->
        Tasks.delete_pending_tasks_for(source, "FastIndexingWorker", include_executing: true)

      _ ->
        :ok
    end
  end

  defp maybe_include_selected_items(multi, _source, []), do: multi

  defp maybe_include_selected_items(multi, source, selected_ids) do
    Ecto.Multi.update_all(
      multi,
      :include_selected,
      media_items_for_source_query(source, selected_ids),
      set: [prevent_download: false, download_prevented_reason: nil]
    )
  end

  defp maybe_enable_source_downloads(multi, _source, false), do: multi

  defp maybe_enable_source_downloads(multi, source, true) do
    changeset = change_source(source, %{download_media: true}, :initial)
    Ecto.Multi.update(multi, :enable_downloads, changeset)
  end

  defp media_items_for_source_query(source, selected_ids \\ nil) do
    query =
      MediaQuery.new()
      |> where(^MediaQuery.for_source(source))

    if is_list(selected_ids) do
      where(query, [m], m.id in ^selected_ids)
    else
      query
    end
  end

  defp normalize_media_item_ids(media_item_ids) do
    media_item_ids
    |> List.wrap()
    |> Enum.map(fn
      id when is_integer(id) ->
        id

      id when is_binary(id) ->
        case Integer.parse(id) do
          {parsed_id, ""} -> parsed_id
          _ -> nil
        end

      _ ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp log_source_created(%{data: %{__meta__: %{state: :built}}}, %Source{} = source) do
    Logger.info(
      "source_created source_id=#{source.id} collection_type=#{source.collection_type} " <>
        "selection_mode=#{source.selection_mode} download_media=#{source.download_media} enabled=#{source.enabled}"
    )
  end

  defp log_source_created(_changeset, _source), do: :ok

  defp validate_saved_title_filter_name_available(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  defp validate_saved_title_filter_name_available(changeset) do
    name = Ecto.Changeset.get_field(changeset, :name)

    if Repo.exists?(from(f in SavedTitleFilter, where: f.name == ^name)) do
      Ecto.Changeset.add_error(changeset, :name, "is already used by another stored filter")
    else
      changeset
    end
  end

  defp validate_saved_title_filter_regex(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  defp validate_saved_title_filter_regex(changeset) do
    regex = Ecto.Changeset.get_field(changeset, :regex)
    sql = if Pinchflat.Database.postgres?(), do: "SELECT '' ~ $1", else: "SELECT regexp_like('', ?)"

    # A savepoint, so a regex Postgres rejects does not abort an enclosing transaction
    result =
      Repo.transaction(fn ->
        case Repo.query(sql, [regex]) do
          {:ok, _} -> :ok
          {:error, _error} -> Repo.rollback(:invalid_regex)
        end
      end)

    case result do
      {:ok, _} -> changeset
      {:error, :invalid_regex} -> Ecto.Changeset.add_error(changeset, :regex, "is not a regex the database can use")
    end
  end
end
