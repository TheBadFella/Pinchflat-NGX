defmodule Pinchflat.Profiles.MediaProfile do
  @moduledoc """
  A media profile is a set of configuration options that can be applied to many media sources
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias __MODULE__
  alias Pinchflat.Downloading.OutputPathBuilder
  alias Pinchflat.Settings.CodecPreferences
  alias Pinchflat.Sources.Source

  @allowed_fields ~w(
    name
    output_path_template
    output_path_template_shorts
    download_subs
    download_auto_subs
    embed_subs
    sub_langs
    download_thumbnail
    embed_thumbnail
    thumbnail_format
    download_source_images
    download_metadata
    embed_metadata
    download_nfo
    sponsorblock_mark_categories
    sponsorblock_remove_categories
    sponsorblock_accurate_cuts
    shorts_behaviour
    livestream_behaviour
    audio_track
    preferred_resolution
    ignore_youtube_super_resolution
    prefer_hdr
    media_container
    video_codec_preference
    audio_codec_preference
    redownload_delay_days
    quality_check_delay_minutes
    retention_period_days
    watch_window_days
    version_retention
    marked_for_deletion_at
  )a

  @required_fields ~w(name output_path_template sponsorblock_accurate_cuts)a

  @sponsorblock_categories ~w(sponsor intro outro selfpromo preview filler interaction music_offtopic hook)

  schema "media_profiles" do
    field :name, :string
    field :redownload_delay_days, :integer
    field :quality_check_delay_minutes, :integer
    field :retention_period_days, :integer
    field :watch_window_days, :integer, default: 0

    field :output_path_template, :string,
      default: "/{{ source_custom_name }}/{{ upload_yyyy_mm_dd }} {{ title }}/{{ title }} [{{ id }}].{{ ext }}"

    field :output_path_template_shorts, :string

    field :download_subs, :boolean, default: false
    field :download_auto_subs, :boolean, default: false
    field :embed_subs, :boolean, default: false
    field :sub_langs, :string, default: "en"

    field :download_thumbnail, :boolean, default: false
    field :embed_thumbnail, :boolean, default: false
    field :thumbnail_format, Ecto.Enum, values: ~w(jpg webp native)a, default: :jpg
    field :download_source_images, :boolean, default: false

    field :download_metadata, :boolean, default: false
    field :embed_metadata, :boolean, default: false

    field :download_nfo, :boolean, default: false
    field :sponsorblock_mark_categories, {:array, :string}, default: []
    field :sponsorblock_remove_categories, {:array, :string}, default: []
    field :sponsorblock_accurate_cuts, :boolean, default: false
    # NOTE: these do NOT speed up indexing - the indexer still has to go
    # through the entire collection to determine if a media is a short or
    # a livestream.
    # NOTE: these can BOTH be set to :only which will download shorts and
    # livestreams _only_ and ignore regular media. The redundant case
    # is when one is set to :only and the other is set to :exclude.
    # See `build_format_clauses` in the Media context for more.
    field :shorts_behaviour, Ecto.Enum, values: ~w(include exclude only)a, default: :include
    field :livestream_behaviour, Ecto.Enum, values: ~w(include exclude only)a, default: :include
    field :audio_track, :string
    field :preferred_resolution, Ecto.Enum, values: ~w(4320p 2160p 1440p 1080p 720p 480p 360p audio)a, default: :"1080p"
    field :ignore_youtube_super_resolution, :boolean, default: false
    field :prefer_hdr, :boolean, default: false
    field :media_container, :string, default: nil
    # nil follows the global codec preferences in Settings
    field :video_codec_preference, :string
    field :audio_codec_preference, :string

    field :version_retention, Ecto.Enum,
      values: ~w(preserve_original keep_best keep_protected)a,
      default: :preserve_original

    field :marked_for_deletion_at, :utc_datetime

    has_many :sources, Source

    timestamps(type: :utc_datetime)
  end

  @doc """
  Returns the yt-dlp `convert_thumbnail` option list for a media profile.
  """
  def thumbnail_convert_opts(%{thumbnail_format: :native}), do: []
  def thumbnail_convert_opts(%{thumbnail_format: :webp}), do: [convert_thumbnail: "webp"]
  def thumbnail_convert_opts(_media_profile), do: [convert_thumbnail: "jpg"]

  @doc """
  Returns the expected thumbnail file extension for a media profile, or `nil` for `:native`.
  """
  def thumbnail_extension(%{thumbnail_format: :native}), do: nil
  def thumbnail_extension(%{thumbnail_format: :webp}), do: ".webp"
  def thumbnail_extension(_media_profile), do: ".jpg"

  @doc false
  def changeset(media_profile, attrs) do
    media_profile
    |> cast(attrs, @allowed_fields)
    |> validate_required(@required_fields)
    # Ensures it ends with `.{{ ext }}` or `.%(ext)s` or similar (with a little wiggle room)
    |> validate_format(:output_path_template, ext_regex(), message: "must end with .{{ ext }}")
    |> validate_format(:output_path_template_shorts, ext_regex(), message: "must end with .{{ ext }}")
    |> validate_output_path_template(:output_path_template)
    |> validate_output_path_template(:output_path_template_shorts)
    |> validate_number(:redownload_delay_days, greater_than_or_equal_to: 0)
    |> validate_number(:quality_check_delay_minutes, greater_than_or_equal_to: 0, less_than_or_equal_to: 2880)
    |> validate_number(:retention_period_days, greater_than: 0)
    |> validate_number(:watch_window_days, greater_than_or_equal_to: 0, less_than_or_equal_to: 365)
    |> check_constraint(:watch_window_days, name: :media_profiles_watch_window_days_check)
    |> validate_required([:version_retention])
    |> check_constraint(:version_retention, name: :media_profiles_version_retention_check)
    |> validate_subset(:sponsorblock_mark_categories, @sponsorblock_categories)
    |> validate_subset(:sponsorblock_remove_categories, @sponsorblock_categories)
    |> validate_sponsorblock_categories_do_not_overlap()
    |> validate_sponsorblock_accurate_cuts()
    |> put_codec_preference(:video_codec_preference, :video)
    |> put_codec_preference(:audio_codec_preference, :audio)
    |> unique_constraint(:name)
  end

  # Blank casts to nil, which means "use the global preferences". A list is
  # validated like the global setting and stored with canonical codec names.
  defp put_codec_preference(changeset, field, kind) do
    case get_change(changeset, field) do
      value when is_binary(value) ->
        case CodecPreferences.validate(kind, value) do
          :ok ->
            canonical = value |> CodecPreferences.parse() |> CodecPreferences.canonical_tokens(kind)
            put_change(changeset, field, if(canonical == [], do: nil, else: CodecPreferences.format(canonical)))

          {:error, message} ->
            add_error(changeset, field, message)
        end

      _ ->
        changeset
    end
  end

  @doc """
  Returns true if the media profile is configured for audio-only / podcast downloads.
  """
  def podcast?(%MediaProfile{preferred_resolution: :audio}), do: true
  def podcast?(%MediaProfile{}), do: false
  def podcast?(_), do: false

  @doc """
  Returns the list of SponsorBlock category identifiers a profile can act on.

  Returns [binary()]
  """
  def sponsorblock_categories, do: @sponsorblock_categories

  defp validate_sponsorblock_accurate_cuts(changeset) do
    if get_field(changeset, :sponsorblock_accurate_cuts) == true and
         (get_field(changeset, :preferred_resolution) == :audio or
            get_field(changeset, :media_container) not in [nil, "mp4"]) do
      add_error(changeset, :sponsorblock_accurate_cuts, "requires an MP4 video profile")
    else
      changeset
    end
  end

  defp validate_sponsorblock_categories_do_not_overlap(changeset) do
    mark = get_field(changeset, :sponsorblock_mark_categories) || []
    remove = get_field(changeset, :sponsorblock_remove_categories) || []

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

  @doc false
  def validate_output_path_template(changeset, field) do
    validate_change(changeset, field, fn ^field, template ->
      case OutputPathBuilder.validate_template(template) do
        :ok -> []
        {:error, message} -> [{field, message}]
      end
    end)
  end

  @doc false
  def ext_regex do
    ~r/\.({{ ?ext ?}}|%\( ?ext ?\)[sS])$/
  end

  @doc false
  def json_exluded_fields do
    ~w(__meta__ __struct__ sources)a
  end

  defimpl Jason.Encoder, for: MediaProfile do
    def encode(value, opts) do
      value
      |> Map.drop(MediaProfile.json_exluded_fields())
      |> Jason.Encode.map(opts)
    end
  end
end
