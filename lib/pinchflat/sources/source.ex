defmodule Pinchflat.Sources.Source do
  @moduledoc """
  The Source schema.
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Pinchflat.Utils.ChangesetUtils

  alias __MODULE__
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Metadata.SourceMetadata
  alias Pinchflat.OtherSites.SiteCookies
  alias Pinchflat.Profiles.MediaProfile
  alias Pinchflat.Repo
  alias Pinchflat.Tasks.Task

  @player_client_options [
    {"Web", :web},
    {"Web Safari", :web_safari},
    {"Web Embedded", :web_embedded},
    {"Web Music", :web_music},
    {"Web Creator", :web_creator},
    {"Mobile Web", :mweb},
    {"iOS", :ios},
    {"VisionOS", :visionos},
    {"Android", :android},
    {"Android VR", :android_vr},
    {"TV", :tv},
    {"TV Downgraded", :tv_downgraded},
    {"TV Simply", :tv_simply}
  ]

  @player_client_values Keyword.values(@player_client_options)
  @cookie_incompatible_player_clients [:android, :ios, :tv_simply]

  @source_type_options [
    {"Automatic", :automatic},
    {"Channel", :channel},
    {"Playlist", :playlist},
    {"Video", :video}
  ]

  @allowed_fields ~w(
    enabled
    collection_name
    collection_id
    collection_type
    owner_channel_id
    source_type
    custom_name
    custom_name_locked
    description
    description_locked
    nfo_filepath
    poster_filepath
    fanart_filepath
    banner_filepath
    series_directory
    index_frequency_minutes
    fast_index
    fast_index_frequency_minutes
    cookie_behaviour
    cookie_site
    player_client
    player_client_fallbacks
    selection_mode
    download_media
    download_public_media
    download_members_only_media
    only_owner_uploads
    playlist_subfolders
    playlist_files
    excluded_playlist_ids
    playlist_filter_mode
    last_indexed_at
    original_url
    download_cutoff_date
    download_cutoff_days
    index_cutoff_date
    retention_period_days
    title_filter_regex
    description_filter_regex
    text_filter_operator
    match_description_hashtags
    download_subdirectory
    media_profile_id
    output_path_template_override
    output_path_template_shorts_override
    episode_number_regex
    episode_season_block_size
    marked_for_deletion_at
    min_duration_seconds
    max_duration_seconds
    watch_window_days
    keep_newest_count
    sponsorblock_mark_categories
    sponsorblock_remove_categories
    title_language
  )a

  # Expensive API calls are made when a source is inserted/updated so
  # we want to ensure that the source is valid before making the call.
  # This way, we check that the other attributes are valid before ensuring
  # that all fields are valid. This is still only one DB insert but it's
  # a two-stage validation process to fail fast before the API call.
  @initially_required_fields ~w(
    index_frequency_minutes
    fast_index
    download_media
    original_url
    media_profile_id
  )a

  @pre_insert_required_fields @initially_required_fields ++
                                ~w(
                                  uuid
                                  custom_name
                                  collection_name
                                  collection_id
                                  collection_type
                                )a

  # YouTube interface languages accepted by yt-dlp's `youtube:lang` extractor argument.
  # yt-dlp matches them case-sensitively, so input is mapped to this spelling.
  @title_language_options [
    {"Afrikaans (af)", "af"},
    {"Albanian (sq)", "sq"},
    {"Amharic (am)", "am"},
    {"Arabic (ar)", "ar"},
    {"Armenian (hy)", "hy"},
    {"Assamese (as)", "as"},
    {"Azerbaijani (az)", "az"},
    {"Basque (eu)", "eu"},
    {"Belarusian (be)", "be"},
    {"Bengali (bn)", "bn"},
    {"Bosnian (bs)", "bs"},
    {"Bulgarian (bg)", "bg"},
    {"Burmese (my)", "my"},
    {"Catalan (ca)", "ca"},
    {"Chinese - Hong Kong (zh-HK)", "zh-HK"},
    {"Chinese - Simplified (zh-CN)", "zh-CN"},
    {"Chinese - Traditional (zh-TW)", "zh-TW"},
    {"Croatian (hr)", "hr"},
    {"Czech (cs)", "cs"},
    {"Danish (da)", "da"},
    {"Dutch (nl)", "nl"},
    {"English (en)", "en"},
    {"English - India (en-IN)", "en-IN"},
    {"English - United Kingdom (en-GB)", "en-GB"},
    {"Estonian (et)", "et"},
    {"Filipino (fil)", "fil"},
    {"Finnish (fi)", "fi"},
    {"French (fr)", "fr"},
    {"French - Canada (fr-CA)", "fr-CA"},
    {"Galician (gl)", "gl"},
    {"Georgian (ka)", "ka"},
    {"German (de)", "de"},
    {"Greek (el)", "el"},
    {"Gujarati (gu)", "gu"},
    {"Hebrew (iw)", "iw"},
    {"Hindi (hi)", "hi"},
    {"Hungarian (hu)", "hu"},
    {"Icelandic (is)", "is"},
    {"Indonesian (id)", "id"},
    {"Italian (it)", "it"},
    {"Japanese (ja)", "ja"},
    {"Kannada (kn)", "kn"},
    {"Kazakh (kk)", "kk"},
    {"Khmer (km)", "km"},
    {"Korean (ko)", "ko"},
    {"Kyrgyz (ky)", "ky"},
    {"Lao (lo)", "lo"},
    {"Latvian (lv)", "lv"},
    {"Lithuanian (lt)", "lt"},
    {"Macedonian (mk)", "mk"},
    {"Malay (ms)", "ms"},
    {"Malayalam (ml)", "ml"},
    {"Marathi (mr)", "mr"},
    {"Mongolian (mn)", "mn"},
    {"Nepali (ne)", "ne"},
    {"Norwegian (no)", "no"},
    {"Odia (or)", "or"},
    {"Persian (fa)", "fa"},
    {"Polish (pl)", "pl"},
    {"Portuguese (pt)", "pt"},
    {"Portuguese - Portugal (pt-PT)", "pt-PT"},
    {"Punjabi (pa)", "pa"},
    {"Romanian (ro)", "ro"},
    {"Russian (ru)", "ru"},
    {"Serbian (sr)", "sr"},
    {"Serbian - Latin (sr-Latn)", "sr-Latn"},
    {"Sinhala (si)", "si"},
    {"Slovak (sk)", "sk"},
    {"Slovenian (sl)", "sl"},
    {"Spanish (es)", "es"},
    {"Spanish - Latin America (es-419)", "es-419"},
    {"Spanish - United States (es-US)", "es-US"},
    {"Swahili (sw)", "sw"},
    {"Swedish (sv)", "sv"},
    {"Tamil (ta)", "ta"},
    {"Telugu (te)", "te"},
    {"Thai (th)", "th"},
    {"Turkish (tr)", "tr"},
    {"Ukrainian (uk)", "uk"},
    {"Urdu (ur)", "ur"},
    {"Uzbek (uz)", "uz"},
    {"Vietnamese (vi)", "vi"},
    {"Zulu (zu)", "zu"}
  ]
  @title_languages Enum.map(@title_language_options, fn {_label, code} -> code end)
  @title_languages_by_downcase Map.new(@title_languages, &{String.downcase(&1), &1})

  schema "sources" do
    field :enabled, :boolean, default: true
    # This is _not_ used as the primary key or internally in the database
    # relations. This is only used to prevent an enumeration attack on the streaming
    # and RSS feed endpoints since those _must_ be public (ie: no basic auth)
    field :uuid, Ecto.UUID

    field :custom_name, :string
    field :custom_name_locked, :boolean, default: false
    field :description, :string
    field :description_locked, :boolean, default: false
    field :collection_name, :string
    field :collection_id, :string
    field :collection_type, Ecto.Enum, values: [:channel, :playlist, :video]
    # The channel that owns this collection. For playlists this is the playlist
    # owner, so items uploaded by other channels can be told apart.
    field :owner_channel_id, :string
    field :only_owner_uploads, :boolean, default: false
    # Channel sources only: file new downloads under a subfolder named after the
    # channel playlist they belong to. See Pinchflat.Sources.PlaylistMemberships.
    field :playlist_subfolders, :boolean, default: false
    # Channel and playlist sources: write .m3u playlist file(s). See Pinchflat.Sources.PlaylistFiles.
    field :playlist_files, :boolean, default: false
    # Holds the selected playlist IDs; `playlist_filter_mode` decides whether
    # they are excluded or are the only playlists downloaded.
    field :excluded_playlist_ids, {:array, :string}, default: []
    field :playlist_filter_mode, Ecto.Enum, values: [:exclude, :include], default: :exclude
    field :playlist_exclusions_synced, :boolean, default: true
    # Set by Pinchflat.Sources.SourceRemoval when YouTube reports the content removed.
    field :removed_at, :utc_datetime
    field :archived_at, :utc_datetime
    field :removed_reason, :string
    field :source_type, Ecto.Enum, values: [:automatic, :channel, :playlist, :video], virtual: true, default: :automatic
    field :index_frequency_minutes, :integer, default: 60 * 24
    field :fast_index, :boolean, default: false
    field :fast_index_frequency_minutes, :integer, default: 10
    field :cookie_behaviour, Ecto.Enum, values: [:disabled, :when_needed, :all_operations], default: :disabled
    field :cookie_site, :string
    field :player_client, Ecto.Enum, values: @player_client_values
    field :player_client_fallbacks, {:array, :string}, default: []
    field :selection_mode, Ecto.Enum, values: [:all, :manual], default: :all
    field :download_media, :boolean, default: true
    # Keep both policies enabled by default so existing sources retain their
    # current behavior after the policy fields are introduced.
    field :download_public_media, :boolean, default: true
    field :download_members_only_media, :boolean, default: false
    field :last_indexed_at, :utc_datetime
    # Only download media items that were published after this date
    field :download_cutoff_date, :date
    # Rolling alternative to download_cutoff_date: only download media published
    # within this many days of the run. Mutually exclusive with the fixed date.
    field :download_cutoff_days, :integer
    # Stop indexing a channel once it reaches media published before this date.
    # Only applied to YouTube channels — their tab listings are newest-first,
    # which is what makes an early abort on an old video safe. Playlists are
    # ordered arbitrarily so this is ignored for them (see SlowIndexingHelpers)
    field :index_cutoff_date, :date
    # nil inherits the profile period; zero explicitly disables age-based cleanup.
    field :retention_period_days, :integer
    # nil inherits the profile value; zero explicitly disables watch window.
    field :watch_window_days, :integer
    # nil is off; otherwise keep only the newest N downloaded/eligible items for this source.
    field :keep_newest_count, :integer
    # nil inherits the profile list; an empty list disables that SponsorBlock action
    # for this source even when the profile enables it.
    field :sponsorblock_mark_categories, {:array, :string}
    field :sponsorblock_remove_categories, {:array, :string}
    field :original_url, :string
    field :title_filter_regex, :string
    field :description_filter_regex, :string
    field :text_filter_operator, Ecto.Enum, values: [:and, :or], default: :or
    # The title filter also checks the description's hashtags, read as one text with the title
    field :match_description_hashtags, :boolean, default: false
    # nil disables translated titles for this source
    field :title_language, :string
    field :download_subdirectory, :string
    field :output_path_template_override, :string
    field :output_path_template_shorts_override, :string
    field :episode_number_regex, :string
    field :episode_season_block_size, :integer

    field :min_duration_seconds, :integer
    field :max_duration_seconds, :integer

    field :series_directory, :string
    field :nfo_filepath, :string
    field :poster_filepath, :string
    field :custom_poster_filename, :string
    field :fanart_filepath, :string
    field :banner_filepath, :string

    field :marked_for_deletion_at, :utc_datetime

    belongs_to :media_profile, MediaProfile

    has_one :metadata, SourceMetadata, on_replace: :update

    has_many :tasks, Task
    has_many :media_items, MediaItem, foreign_key: :source_id, preload_order: [asc: :id]

    timestamps(type: :utc_datetime)
  end

  @doc """
  Returns the effective age-based retention period for a source with a loaded media profile.
  A nil source value inherits; zero disables age-based deletion.
  """
  def effective_retention_period_days(%__MODULE__{
        retention_period_days: nil,
        media_profile: %MediaProfile{} = profile
      }),
      do: profile.retention_period_days

  def effective_retention_period_days(%__MODULE__{retention_period_days: days}), do: days

  @doc """
  Returns the effective watch window (days) for a source with a loaded media profile.
  A nil source value inherits; zero disables the watch window.
  """
  def effective_watch_window_days(%__MODULE__{
        watch_window_days: nil,
        media_profile: %MediaProfile{} = profile
      }),
      do: profile.watch_window_days

  def effective_watch_window_days(%__MODULE__{watch_window_days: days}), do: days

  @doc """
  Returns the effective download cutoff date for a source, changeset, or map.

  A fixed `download_cutoff_date` takes precedence. Otherwise a positive
  `download_cutoff_days` is resolved against `today` as a rolling window.
  Returns `nil` when neither is set.
  """
  def effective_download_cutoff_date(source_or_changeset, today \\ Date.utc_today())

  def effective_download_cutoff_date(%Ecto.Changeset{} = changeset, today) do
    effective_cutoff(
      get_field(changeset, :download_cutoff_date),
      get_field(changeset, :download_cutoff_days),
      today
    )
  end

  def effective_download_cutoff_date(%__MODULE__{} = source, today) do
    effective_cutoff(source.download_cutoff_date, source.download_cutoff_days, today)
  end

  def effective_download_cutoff_date(source, today) when is_map(source) do
    effective_cutoff(Map.get(source, :download_cutoff_date), Map.get(source, :download_cutoff_days), today)
  end

  defp effective_cutoff(%Date{} = date, _days, _today), do: date

  defp effective_cutoff(_date, days, today) when is_integer(days) and days > 0, do: Date.add(today, -days)

  defp effective_cutoff(_date, _days, _today), do: nil

  @doc """
  Returns true when `source` is a channel with an `index_cutoff_date` and
  `published` resolves to a UTC date strictly before that cutoff.

  Missing or unparseable dates return false.
  """
  def before_index_cutoff?(%__MODULE__{collection_type: :channel, index_cutoff_date: %Date{} = cutoff}, published) do
    case parse_published_date(published) do
      %Date{} = date -> Date.compare(date, cutoff) == :lt
      nil -> false
    end
  end

  def before_index_cutoff?(_source, _published), do: false

  defp parse_published_date(%DateTime{} = datetime), do: DateTime.to_date(datetime)
  defp parse_published_date(%NaiveDateTime{} = naive_datetime), do: NaiveDateTime.to_date(naive_datetime)
  defp parse_published_date(%Date{} = date), do: date

  defp parse_published_date(value) when is_binary(value) do
    trimmed = String.trim(value)

    case DateTime.from_iso8601(trimmed) do
      {:ok, datetime, _offset} ->
        DateTime.to_date(datetime)

      _ ->
        case Date.from_iso8601(trimmed) do
          {:ok, date} -> date
          _ -> nil
        end
    end
  end

  defp parse_published_date(_value), do: nil

  @doc """
  Returns the SponsorBlock categories to remove for a source with a loaded media profile.
  A nil source value inherits the profile list; an empty list disables the action.
  """
  def effective_sponsorblock_remove_categories(%__MODULE__{} = source, media_profile \\ nil) do
    effective_sponsorblock_categories(source, :sponsorblock_remove_categories, media_profile)
  end

  @doc """
  Returns the SponsorBlock categories to mark as chapters for a source with a loaded
  media profile. A nil source value inherits the profile list; an empty list disables
  the action.
  """
  def effective_sponsorblock_mark_categories(%__MODULE__{} = source, media_profile \\ nil) do
    effective_sponsorblock_categories(source, :sponsorblock_mark_categories, media_profile)
  end

  defp effective_sponsorblock_categories(%__MODULE__{} = source, field, media_profile) do
    effective_sponsorblock_value(Map.fetch!(source, field), media_profile || source.media_profile, field)
  end

  defp effective_sponsorblock_value(nil, %MediaProfile{} = profile, field),
    do: Map.fetch!(profile, field) || []

  defp effective_sponsorblock_value(nil, _media_profile, _field), do: []
  defp effective_sponsorblock_value(categories, _media_profile, _field), do: categories

  @doc "Returns whether a source was added through the experimental other-sites downloader."
  def other_site?(%__MODULE__{collection_id: "yt-dlp:" <> _}), do: true
  def other_site?(_), do: false

  @doc """
  Builds an offline YouTube channel from user-supplied metadata.
  """
  def archived_channel_changeset(attrs) do
    input =
      %__MODULE__{}
      |> cast(attrs, [:custom_name, :collection_id, :description, :media_profile_id])
      |> update_change(:collection_id, &String.trim/1)
      |> validate_required([:custom_name, :collection_id, :media_profile_id])
      |> validate_format(:collection_id, ~r/\AUC[A-Za-z0-9_-]{22}\z/,
        message: "must be a YouTube channel ID starting with UC"
      )

    if input.valid? do
      channel_id = get_field(input, :collection_id)

      %__MODULE__{}
      |> changeset(
        %{
          custom_name: get_field(input, :custom_name),
          collection_name: get_field(input, :custom_name),
          collection_id: channel_id,
          owner_channel_id: channel_id,
          collection_type: :channel,
          description: get_field(input, :description),
          media_profile_id: get_field(input, :media_profile_id),
          original_url: "https://www.youtube.com/channel/" <> channel_id,
          enabled: false,
          fast_index: false,
          download_media: false
        },
        :pre_insert
      )
      |> put_change(:archived_at, DateTime.utc_now(:second))
      |> foreign_key_constraint(:media_profile_id)
    else
      input
    end
  end

  @doc "Returns whether a source is an offline archive."
  def archived?(%__MODULE__{archived_at: archived_at}), do: not is_nil(archived_at)

  @doc false
  def changeset(source, attrs, validation_stage \\ :initial) do
    # See above for rationale
    required_fields =
      if validation_stage == :initial do
        @initially_required_fields
      else
        @pre_insert_required_fields
      end

    source
    |> cast(attrs, @allowed_fields)
    |> validate_archived_changes()
    |> clear_removed_when_enabled()
    |> clear_video_source_filters()
    |> normalize_playlist_exclusions()
    |> update_change(:original_url, &normalize_youtube_host/1)
    |> normalize_show_url()
    |> normalize_playlist_watch_url()
    |> dynamic_default(:custom_name, fn cs -> get_field(cs, :collection_name) end)
    |> dynamic_default(:uuid, fn _ -> Ecto.UUID.generate() end)
    |> validate_required(required_fields)
    |> validate_required([:text_filter_operator, :playlist_filter_mode])
    |> validate_original_url()
    |> validate_other_site_url()
    |> normalize_and_validate_cookie_site()
    |> validate_filter_regex(:title_filter_regex)
    |> validate_filter_regex(:description_filter_regex)
    |> normalize_episode_number_regex()
    |> validate_episode_number_regex()
    |> validate_number(:episode_season_block_size, greater_than_or_equal_to: 1, less_than_or_equal_to: 100_000)
    |> normalize_title_language()
    |> validate_title_language()
    |> validate_playlist_exclusions()
    |> normalize_download_subdirectory()
    |> validate_download_subdirectory()
    |> validate_min_and_max_durations()
    |> validate_number(:download_cutoff_days, greater_than: 0)
    |> validate_number(:fast_index_frequency_minutes, greater_than_or_equal_to: 10)
    |> validate_download_cutoff_exclusivity()
    |> validate_index_cutoff_date()
    |> normalize_player_client_fallbacks()
    |> validate_player_client_fallbacks()
    |> validate_player_client_cookie_compatibility()
    |> validate_number(:retention_period_days, greater_than_or_equal_to: 0)
    |> validate_number(:watch_window_days, greater_than_or_equal_to: 0, less_than_or_equal_to: 365)
    |> check_constraint(:watch_window_days, name: :sources_watch_window_days_check)
    |> validate_number(:keep_newest_count, greater_than: 0)
    |> check_constraint(:keep_newest_count, name: :sources_keep_newest_count_check)
    |> validate_subset(:sponsorblock_mark_categories, MediaProfile.sponsorblock_categories())
    |> validate_subset(:sponsorblock_remove_categories, MediaProfile.sponsorblock_categories())
    |> validate_sponsorblock_categories_do_not_overlap()
    # Ensures it ends with `.{{ ext }}` or `.%(ext)s` or similar (with a little wiggle room)
    |> validate_format(:output_path_template_override, MediaProfile.ext_regex(), message: "must end with .{{ ext }}")
    |> validate_format(:output_path_template_shorts_override, MediaProfile.ext_regex(),
      message: "must end with .{{ ext }}"
    )
    |> MediaProfile.validate_output_path_template(:output_path_template_override)
    |> MediaProfile.validate_output_path_template(:output_path_template_shorts_override)
    |> cast_assoc(:metadata, with: &SourceMetadata.changeset/2, required: false)
    |> unique_constraint([:collection_id, :media_profile_id, :title_filter_regex], error_key: :original_url)
  end

  defp validate_archived_changes(%{data: %__MODULE__{archived_at: archived_at}} = changeset)
       when not is_nil(archived_at) do
    changeset
    |> validate_change(:enabled, fn :enabled, enabled ->
      if enabled, do: [enabled: "activate this archived channel first"], else: []
    end)
    |> validate_change(:download_media, fn :download_media, enabled ->
      if enabled, do: [download_media: "activate this archived channel first"], else: []
    end)
    |> validate_change(:original_url, fn :original_url, _url ->
      [original_url: "the channel URL is fixed while archived"]
    end)
  end

  defp validate_archived_changes(changeset), do: changeset

  @doc """
  Returns the finite list of supported YouTube player-client choices.

  The `nil`/Default choice is rendered by the source form and is intentionally
  not part of this list because it means that yt-dlp should receive no override.
  """
  def player_client_options, do: @player_client_options

  @doc """
  Returns the finite set of player-client atoms accepted by the schema.
  """
  def player_client_values, do: @player_client_values

  @doc """
  Returns the display label for a player-client value.
  """
  def player_client_label(nil), do: "Default"

  def player_client_label(player_client) when is_atom(player_client) do
    case Enum.find(@player_client_options, fn {_label, val} -> val == player_client end) do
      {label, _val} -> label
      nil -> to_string(player_client)
    end
  end

  def player_client_label(player_client) when is_binary(player_client) do
    case Enum.find(@player_client_options, fn {_label, val} -> to_string(val) == player_client end) do
      {label, _val} -> label
      nil -> player_client
    end
  end

  @doc """
  Returns the list of player clients that do not support account cookies.
  """
  def cookie_incompatible_player_clients, do: @cookie_incompatible_player_clients

  @doc """
  Returns the effective ordered client chain as a list of atoms (or `[nil]`).
  Guarantees:
  - Deduplicated
  - At most 4 clients total
  - If primary is nil and fallbacks is empty: `[nil]`
  """
  def effective_client_chain(nil), do: [nil]
  def effective_client_chain(%Source{player_client: nil, player_client_fallbacks: []}), do: [nil]
  def effective_client_chain(%Source{player_client: nil, player_client_fallbacks: nil}), do: [nil]

  def effective_client_chain(%Source{player_client: primary, player_client_fallbacks: fallbacks}) do
    valid_atoms_map = Map.new(@player_client_values, fn a -> {to_string(a), a} end)

    converted_fallbacks =
      (fallbacks || [])
      |> Enum.map(fn
        a when is_atom(a) -> a
        s when is_binary(s) -> Map.get(valid_atoms_map, s)
      end)
      |> Enum.reject(&is_nil/1)

    chain =
      [primary | converted_fallbacks]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.take(4)

    case chain do
      [] -> [nil]
      items -> items
    end
  end

  @doc """
  Returns the source-type choices shown while creating a source.

  The selected value is transient form state. The persisted source type remains
  collection_type, which is populated from inspected source metadata.
  """
  def source_type_options, do: @source_type_options

  @doc false
  def filepath_attributes do
    ~w(nfo_filepath fanart_filepath poster_filepath banner_filepath)a
  end

  @doc false
  def json_exluded_fields do
    ~w(__meta__ __struct__ metadata tasks media_items custom_poster_filename source_type playlist_exclusions_synced)a
  end

  @doc false
  def to_json_map(%Source{} = source) do
    excluded_fields = json_exluded_fields()

    source
    |> Map.from_struct()
    |> Enum.reject(fn {key, value} ->
      key in excluded_fields || match?(%Ecto.Association.NotLoaded{}, value)
    end)
    |> Enum.into(%{})
    |> then(fn fields ->
      if match?(%MediaProfile{}, source.media_profile) do
        Map.put(fields, :effective_retention_period_days, effective_retention_period_days(source))
      else
        fields
      end
    end)
  end

  def youtube_video_url?(url) when is_binary(url) do
    url = normalize_youtube_host(url)

    youtube_patterns = [
      ~r<^https?://(?:www\.)?youtube\.com/watch\?[^#]*\bv=[^&]+>,
      ~r<^https?://(?:www\.)?youtube\.com/shorts/[^/?#]+>,
      ~r<^https?://(?:www\.)?youtube\.com/embed/[^/?#]+>,
      ~r<^https?://youtu\.be/[^/?#]+>
    ]

    Enum.any?(youtube_patterns, &Regex.match?(&1, url))
  end

  def youtube_video_url?(_url), do: false

  def supported_youtube_url?(url) when is_binary(url) do
    url = normalize_youtube_host(url)

    supported_patterns = [
      ~r<^https?://(?:www\.)?youtube\.com/channel/[^/?#]+(?:/(?:featured|videos|shorts|streams|live))?$>,
      ~r<^https?://(?:www\.)?youtube\.com/@[^/?#]+(?:/(?:featured|videos|shorts|streams|live))?$>,
      ~r<^https?://(?:www\.)?youtube\.com/c/[^/?#]+(?:/(?:featured|videos|shorts|streams|live))?$>,
      ~r<^https?://(?:www\.)?youtube\.com/user/[^/?#]+(?:/(?:featured|videos|shorts|streams|live))?$>,
      ~r<^https?://(?:www\.)?youtube\.com/playlist\?list=[^&]+>
    ]

    youtube_video_url?(url) ||
      Enum.any?(supported_patterns, &Regex.match?(&1, url)) ||
      supported_youtube_custom_path?(url)
  end

  def supported_youtube_url?(_url), do: false

  defp normalize_youtube_host(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, port: port, userinfo: nil} = uri}
      when (scheme == "https" and port == 443) or (scheme == "http" and port == 80) ->
        if is_binary(host) and String.downcase(host) in ["music.youtube.com", "m.youtube.com"] do
          URI.to_string(%{uri | host: "www.youtube.com"})
        else
          url
        end

      _ ->
        url
    end
  end

  defp normalize_youtube_host(url), do: url

  @doc """
  Returns the playlist ID in a video URL opened from a playlist, such as
  `watch?v=abc&list=PLxyz`, or nil. Mixes (`RD...` lists) are generated for
  each viewer and never count as playlists; YouTube Music's curated
  `RDCLAK...` playlists do.
  """
  def playlist_id_in_video_url(url) when is_binary(url) do
    with true <- youtube_video_url?(url),
         list when is_binary(list) <- URI.decode_query(URI.parse(url).query || "")["list"],
         true <- Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, list),
         false <- String.starts_with?(list, "RD") and not String.starts_with?(list, "RDCLAK") do
      list
    else
      _ -> nil
    end
  end

  def playlist_id_in_video_url(_url), do: nil

  # A new Automatic or Playlist source given a video opened from a playlist
  # follows the playlist, as the URL's list parameter asks. Video sources keep
  # the video, and existing sources keep their saved URL.
  defp normalize_playlist_watch_url(%Ecto.Changeset{data: %{id: nil}} = changeset) do
    source_type = get_field(changeset, :source_type)
    update_change(changeset, :original_url, &normalize_playlist_watch_url(&1, source_type))
  end

  defp normalize_playlist_watch_url(changeset), do: changeset

  @doc false
  def normalize_playlist_watch_url(url, source_type) when source_type in [:automatic, :playlist] do
    case playlist_id_in_video_url(url) do
      nil -> url
      "WL" when source_type == :automatic -> url
      playlist_id -> "https://www.youtube.com/playlist?list=#{playlist_id}"
    end
  end

  def normalize_playlist_watch_url(url, _source_type), do: url

  defp normalize_show_url(changeset) do
    update_change(changeset, :original_url, fn url ->
      case URI.parse(url || "") do
        %URI{scheme: scheme, host: host, path: "/show/VL" <> playlist_id, userinfo: nil}
        when scheme in ["http", "https"] and host in ["youtube.com", "www.youtube.com"] ->
          if Regex.match?(~r/\APL[A-Za-z0-9_-]+\z/, playlist_id) do
            "https://www.youtube.com/playlist?list=#{playlist_id}"
          else
            url
          end

        _ ->
          url
      end
    end)
  end

  defp validate_original_url(%{changes: %{original_url: url}} = changeset) when is_binary(url) do
    if String.contains?(url, ["youtube.com", "youtu.be"]) && !supported_youtube_url?(url) do
      add_error(changeset, :original_url, "must be a channel, playlist, or single video URL")
    else
      changeset
    end
  end

  defp validate_original_url(changeset), do: changeset

  defp validate_other_site_url(changeset) do
    # Retargeting through the source form would replace the site's identity with a bare video ID.
    if other_site?(changeset.data) and changed?(changeset, :original_url) do
      add_error(
        changeset,
        :original_url,
        "Add a different video from Other Websites instead of changing this source URL."
      )
    else
      changeset
    end
  end

  defp normalize_and_validate_cookie_site(changeset) do
    if other_site_changeset?(changeset) do
      changeset
      |> update_change(:cookie_site, fn
        value when is_binary(value) ->
          case value |> String.trim() |> String.downcase() do
            "" -> nil
            normalized -> normalized
          end

        value ->
          value
      end)
      |> validate_change(:cookie_site, fn :cookie_site, site ->
        if SiteCookies.valid_site?(site) do
          []
        else
          [cookie_site: "must be a valid hostname"]
        end
      end)
    else
      if get_field(changeset, :cookie_site), do: put_change(changeset, :cookie_site, nil), else: changeset
    end
  end

  defp other_site_changeset?(changeset) do
    case get_field(changeset, :collection_id) do
      "yt-dlp:" <> _ -> true
      _ -> false
    end
  end

  defp normalize_download_subdirectory(changeset) do
    update_change(changeset, :download_subdirectory, fn
      nil ->
        nil

      value ->
        value
        |> String.trim()
        |> String.replace("\\", "/")
        |> String.trim("/")
        |> case do
          "" -> nil
          normalized -> normalized
        end
    end)
  end

  defp validate_download_subdirectory(changeset) do
    validate_change(changeset, :download_subdirectory, fn :download_subdirectory, value ->
      cond do
        is_nil(value) ->
          []

        String.starts_with?(value, "/") ->
          [download_subdirectory: "must be a relative path under the media root"]

        Regex.match?(~r/^[A-Za-z]:/, value) ->
          [download_subdirectory: "must be a relative path under the media root"]

        Enum.any?(String.split(value, "/", trim: true), &(&1 == "..")) ->
          [download_subdirectory: "cannot contain parent directory segments"]

        true ->
          []
      end
    end)
  end

  defp supported_youtube_custom_path?(url) do
    case URI.parse(url) do
      %URI{host: host, path: path}
      when host in ["youtube.com", "www.youtube.com"] and is_binary(path) ->
        case String.split(path, "/", trim: true) do
          [segment] ->
            valid_youtube_custom_path_segment?(segment)

          [segment, suffix] when suffix in ["featured", "videos"] ->
            valid_youtube_custom_path_segment?(segment)

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp valid_youtube_custom_path_segment?(segment) do
    segment != "" &&
      segment not in ~w(channel user c watch watch_videos playlist feed results shorts embed live clip) &&
      !String.starts_with?(segment, "@")
  end

  defp normalize_playlist_exclusions(changeset) do
    non_channel? =
      case get_field(changeset, :collection_type) do
        nil -> get_field(changeset, :source_type) in [:playlist, :video]
        type -> type in [:playlist, :video]
      end

    changeset =
      if non_channel? do
        changeset
        |> put_change(:excluded_playlist_ids, [])
        |> put_change(:playlist_filter_mode, :exclude)
      else
        changeset =
          update_change(changeset, :excluded_playlist_ids, fn ids ->
            ids |> List.wrap() |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq() |> Enum.sort()
          end)

        # An empty include selection means no filter, which matches exclude mode with an empty list.
        if get_field(changeset, :playlist_filter_mode) == :include and
             get_field(changeset, :excluded_playlist_ids) == [] do
          put_change(changeset, :playlist_filter_mode, :exclude)
        else
          changeset
        end
      end

    if changed?(changeset, :excluded_playlist_ids) or changed?(changeset, :collection_id) or
         changed?(changeset, :playlist_filter_mode) do
      force_change(changeset, :playlist_exclusions_synced, get_field(changeset, :excluded_playlist_ids) == [])
    else
      changeset
    end
  end

  defp validate_playlist_exclusions(changeset) do
    changeset
    |> validate_length(:excluded_playlist_ids, max: 100)
    |> validate_change(:excluded_playlist_ids, fn :excluded_playlist_ids, ids ->
      if Enum.all?(ids, &Regex.match?(~r/\A[A-Za-z0-9_-]{1,100}\z/, &1)),
        do: [],
        else: [excluded_playlist_ids: "must contain valid YouTube playlist IDs"]
    end)
  end

  defp validate_filter_regex(changeset, field) do
    validate_change(changeset, field, fn _, regex ->
      case validate_regex(regex) do
        {:ok, _} -> []
        _ -> [{field, "is invalid"}]
      end
    end)
  end

  @doc """
  Returns `{label, code}` options for the source title language selector.
  """
  def title_language_options do
    @title_language_options
  end

  defp normalize_title_language(changeset) do
    update_change(changeset, :title_language, fn
      value when is_binary(value) -> Map.get(@title_languages_by_downcase, String.downcase(value), value)
      value -> value
    end)
  end

  defp validate_title_language(changeset) do
    validate_inclusion(changeset, :title_language, @title_languages,
      message: "must be a YouTube language code such as en, ja, pt-PT or zh-CN"
    )
  end

  defp validate_regex(regex) do
    if Pinchflat.Database.postgres?() do
      opts = if Repo.in_transaction?(), do: [mode: :savepoint], else: []
      Repo.query("SELECT '' ~ $1", [regex], opts)
    else
      Repo.query("SELECT regexp_like('', ?)", [regex])
    end
  end

  # A source configures its download cutoff either as a fixed date or as a
  # rolling number of days. Both at once would be ambiguous.
  defp validate_download_cutoff_exclusivity(changeset) do
    if get_field(changeset, :download_cutoff_date) && get_field(changeset, :download_cutoff_days) do
      add_error(changeset, :download_cutoff_days, "must be blank when a download cutoff date is set")
    else
      changeset
    end
  end

  # An indexing cutoff after the download cutoff would stop indexing before
  # reaching media the download cutoff still allows — that media would never be
  # indexed, so it could never be downloaded
  # Cutoffs and download filters choose media from a channel or playlist. On a
  # single video source they can only block the one video the user asked for,
  # and the form hides them, so a value left over from another source type is cleared.
  @video_source_cleared_fields [
    :index_cutoff_date,
    :download_cutoff_date,
    :download_cutoff_days,
    :title_filter_regex,
    :description_filter_regex,
    :min_duration_seconds,
    :max_duration_seconds
  ]

  defp normalize_episode_number_regex(changeset) do
    case get_change(changeset, :episode_number_regex) do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        put_change(changeset, :episode_number_regex, if(trimmed == "", do: nil, else: trimmed))

      _ ->
        changeset
    end
  end

  defp validate_episode_number_regex(changeset) do
    validate_change(changeset, :episode_number_regex, fn :episode_number_regex, pattern ->
      case Regex.compile(pattern, "iu") do
        {:ok, _} -> []
        {:error, _} -> [episode_number_regex: "is not a valid regular expression"]
      end
    end)
  end

  # Turning a removed source back on is how the user says to check it again.
  defp clear_removed_when_enabled(changeset) do
    if get_change(changeset, :enabled) == true do
      changeset |> put_change(:removed_at, nil) |> put_change(:removed_reason, nil)
    else
      changeset
    end
  end

  defp clear_video_source_filters(changeset) do
    if video_source_changeset?(changeset) do
      Enum.reduce(@video_source_cleared_fields, changeset, fn field, cs ->
        if get_field(cs, field), do: put_change(cs, field, nil), else: cs
      end)
    else
      changeset
    end
  end

  defp video_source_changeset?(changeset) do
    case get_field(changeset, :collection_type) do
      nil -> get_field(changeset, :source_type) == :video
      collection_type -> collection_type == :video
    end
  end

  defp validate_index_cutoff_date(changeset) do
    video_source? = video_source_changeset?(changeset)

    index_cutoff = get_field(changeset, :index_cutoff_date)
    download_cutoff = effective_download_cutoff_date(changeset)

    if not video_source? && index_cutoff && download_cutoff && Date.compare(index_cutoff, download_cutoff) == :gt do
      add_error(changeset, :index_cutoff_date, "must be on or before the download cutoff date")
    else
      changeset
    end
  end

  defp normalize_player_client_fallbacks(changeset) do
    case get_change(changeset, :player_client_fallbacks) do
      list when is_list(list) ->
        cleaned =
          list
          |> Enum.map(&to_string/1)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))

        put_change(changeset, :player_client_fallbacks, cleaned)

      _ ->
        changeset
    end
  end

  defp validate_player_client_fallbacks(changeset) do
    player_client = get_field(changeset, :player_client)
    fallbacks = get_field(changeset, :player_client_fallbacks) || []

    valid_client_strings = Enum.map(@player_client_values, &to_string/1)

    invalid_entries =
      Enum.reject(fallbacks, fn
        entry when is_binary(entry) -> entry in valid_client_strings
        entry when is_atom(entry) -> entry in @player_client_values
        _ -> false
      end)

    cond do
      not is_list(fallbacks) ->
        add_error(changeset, :player_client_fallbacks, "must be a list")

      invalid_entries != [] ->
        add_error(
          changeset,
          :player_client_fallbacks,
          "contains unsupported clients: #{Enum.join(invalid_entries, ", ")}"
        )

      is_nil(player_client) and fallbacks != [] ->
        add_error(changeset, :player_client, "is required when fallback clients are configured")

      length(Enum.uniq(fallbacks)) != length(fallbacks) ->
        add_error(changeset, :player_client_fallbacks, "contains duplicate clients")

      player_client != nil and to_string(player_client) in Enum.map(fallbacks, &to_string/1) ->
        add_error(changeset, :player_client_fallbacks, "cannot include the primary client")

      if(player_client, do: 1, else: 0) + length(fallbacks) > 4 ->
        add_error(changeset, :player_client_fallbacks, "cannot exceed 4 total explicit clients")

      true ->
        changeset
    end
  end

  defp validate_player_client_cookie_compatibility(changeset) do
    player_client = get_field(changeset, :player_client)
    fallbacks = get_field(changeset, :player_client_fallbacks) || []
    cookie_behaviour = get_field(changeset, :cookie_behaviour)

    valid_atoms_map = Map.new(@player_client_values, fn a -> {to_string(a), a} end)

    all_clients =
      [player_client | fallbacks]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(fn
        c when is_atom(c) -> c
        c when is_binary(c) -> Map.get(valid_atoms_map, c)
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Enum.reduce(all_clients, changeset, fn client, cs ->
      cond do
        client == :web_creator and cookie_behaviour == :disabled ->
          if client == player_client do
            add_error(cs, :player_client, "requires account cookies; select When Needed or All Operations")
          else
            add_error(
              cs,
              :player_client_fallbacks,
              "#{player_client_label(client)} requires account cookies; select When Needed or All Operations"
            )
          end

        client in @cookie_incompatible_player_clients and cookie_behaviour != :disabled ->
          if client == player_client do
            add_error(cs, :player_client, "does not support account cookies; set Cookie Behaviour to Disabled")
          else
            add_error(
              cs,
              :player_client_fallbacks,
              "#{player_client_label(client)} does not support account cookies; set Cookie Behaviour to Disabled"
            )
          end

        true ->
          cs
      end
    end)
  end

  # Mirrors the profile's rule. Uses the effective lists when the profile is
  # already loaded on the source, so an inherited list is checked against an
  # overridden one. When it is not loaded, only the source's own values are
  # compared, and anything left nil inherits without being checked here.
  defp validate_sponsorblock_categories_do_not_overlap(changeset) do
    mark = effective_sponsorblock_changeset_categories(changeset, :sponsorblock_mark_categories)
    remove = effective_sponsorblock_changeset_categories(changeset, :sponsorblock_remove_categories)

    case Enum.filter(mark, &(&1 in remove)) do
      [] ->
        changeset

      overlap ->
        add_error(
          changeset,
          :sponsorblock_mark_categories,
          "can't mark and remove the same category: #{Enum.join(overlap, ", ")}"
        )
    end
  end

  defp effective_sponsorblock_changeset_categories(changeset, field) do
    effective_sponsorblock_value(get_field(changeset, field), changeset.data.media_profile, field)
  end

  defp validate_min_and_max_durations(changeset) do
    min_duration = get_change(changeset, :min_duration_seconds)
    max_duration = get_change(changeset, :max_duration_seconds)

    case {min_duration, max_duration} do
      {min, max} when is_nil(min) or is_nil(max) -> changeset
      {min, max} when min >= max -> add_error(changeset, :max_duration_seconds, "must be greater than minumum duration")
      _ -> changeset
    end
  end

  defimpl Jason.Encoder, for: Source do
    def encode(value, opts) do
      value
      |> Source.to_json_map()
      |> Jason.Encode.map(opts)
    end
  end
end
