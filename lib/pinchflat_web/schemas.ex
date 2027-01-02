defmodule PinchflatWeb.Schemas do
  @moduledoc """
  OpenAPI schemas for the Pinchflat-ngx API.
  """

  alias OpenApiSpex.Schema

  defmodule HealthResponse do
    @moduledoc """
    Schema for health check response.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "HealthResponse",
      description: "Health check response",
      type: :object,
      properties: %{
        status: %Schema{type: :string, description: "Health status", example: "ok"}
      },
      required: [:status]
    })
  end

  defmodule MediaProfile do
    @moduledoc """
    Schema for a media profile.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MediaProfile",
      description: "Configuration profile for media downloads",
      type: :object,
      properties: %{
        id: %Schema{type: :integer, description: "Internal database ID", example: 1},
        name: %Schema{type: :string, description: "Profile name", example: "HD Videos"},
        version_retention: %Schema{
          type: :string,
          enum: ["preserve_original", "keep_best", "keep_protected"],
          description:
            "Saved versions when a watched file is replaced. preserve_original keeps the first download. keep_best keeps a rollback copy only until the replacement commits. keep_protected behaves like keep_best until a version is protected on the media page, then keeps that one. Changing this never alters an existing saved copy."
        },
        watch_window_days: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 365,
          description:
            "Watch window in days, counted from an item's first completed local download. 0 disables watching. 1-365 watches the remote item for that many days, keeps a saved original before any replacement, and blocks replacement after a suspected remote change until a second matching check.",
          example: 0
        },
        output_path_template_shorts: %Schema{
          type: :string,
          nullable: true,
          description: "Optional YouTube Shorts output template; blank uses the primary template"
        },
        output_path_template: %Schema{
          type: :string,
          description: "Template for output file paths",
          example: "/{{ source_custom_name }}/{{ upload_yyyy_mm_dd }} {{ title }}/{{ title }} [{{ id }}].{{ ext }}"
        },
        download_subs: %Schema{type: :boolean, description: "Download subtitles", example: false},
        download_auto_subs: %Schema{type: :boolean, description: "Download auto-generated subtitles", example: false},
        embed_subs: %Schema{type: :boolean, description: "Embed subtitles into media file", example: false},
        sub_langs: %Schema{type: :string, description: "Subtitle languages", example: "en"},
        download_thumbnail: %Schema{type: :boolean, description: "Download thumbnail", example: true},
        embed_thumbnail: %Schema{type: :boolean, description: "Embed thumbnail into media file", example: true},
        thumbnail_format: %Schema{
          type: :string,
          enum: [:jpg, :webp, :native],
          description: "Output format for downloaded and embedded thumbnails",
          example: :jpg
        },
        download_source_images: %Schema{type: :boolean, description: "Download source images", example: false},
        download_metadata: %Schema{type: :boolean, description: "Download metadata", example: true},
        embed_metadata: %Schema{type: :boolean, description: "Embed metadata into media file", example: true},
        download_nfo: %Schema{type: :boolean, description: "Download NFO file", example: false},
        sponsorblock_accurate_cuts: %Schema{
          type: :boolean,
          description: "Re-encode MP4 video to H.264 and AAC when removing SponsorBlock segments",
          example: false
        },
        sponsorblock_behaviour: %Schema{
          type: :string,
          enum: [:disabled, :mark, :remove],
          description: "SponsorBlock behavior",
          example: :disabled
        },
        sponsorblock_categories: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "SponsorBlock categories",
          example: ["sponsor", "intro"]
        },
        shorts_behaviour: %Schema{
          type: :string,
          enum: [:include, :exclude, :only],
          description: "Shorts handling behavior",
          example: :include
        },
        livestream_behaviour: %Schema{
          type: :string,
          enum: [:include, :exclude, :only],
          description: "Livestream handling behavior",
          example: :include
        },
        audio_track: %Schema{type: :string, nullable: true, description: "Preferred audio track", example: nil},
        prefer_hdr: %Schema{
          type: :boolean,
          description: "Prefer HDR video formats ahead of codec preferences at the selected resolution",
          example: false
        },
        preferred_resolution: %Schema{
          type: :string,
          enum: [:"4320p", :"2160p", :"1440p", :"1080p", :"720p", :"480p", :"360p", :audio],
          description: "Preferred video resolution",
          example: :"1080p"
        },
        media_container: %Schema{type: :string, nullable: true, description: "Media container format", example: "mp4"},
        video_codec_preference: %Schema{
          type: :string,
          nullable: true,
          description: "Comma-separated video codec preference in priority order. Null follows the global setting.",
          example: "av1,vp9"
        },
        audio_codec_preference: %Schema{
          type: :string,
          nullable: true,
          description: "Comma-separated audio codec preference in priority order. Null follows the global setting.",
          example: "opus,m4a"
        },
        retention_period_days: %Schema{
          type: :integer,
          nullable: true,
          minimum: 1,
          description: "Optional default retention for inheriting sources, counted from download time"
        },
        redownload_delay_days: %Schema{
          type: :integer,
          nullable: true,
          description: "Delay before redownloading",
          example: nil
        },
        quality_check_delay_minutes: %Schema{
          type: :integer,
          nullable: true,
          minimum: 0,
          maximum: 2880,
          description:
            "Minutes after a fresh download to check once for a better version; null or 0 turns the check off",
          example: nil
        },
        inserted_at: %Schema{type: :string, format: :date_time, description: "Creation timestamp"},
        updated_at: %Schema{type: :string, format: :date_time, description: "Last update timestamp"}
      },
      required: [:id, :name, :output_path_template]
    })
  end

  defmodule Source do
    @moduledoc """
    Schema for a source (channel, playlist, or single video).
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "Source",
      description: "A media source (YouTube channel, playlist, or single video)",
      type: :object,
      properties: %{
        id: %Schema{type: :integer, description: "Internal database ID", example: 1},
        uuid: %Schema{
          type: :string,
          format: :uuid,
          description: "Public unique identifier",
          example: "a1b2c3d4-e5f6-7890-abcd-ef1234567890"
        },
        enabled: %Schema{type: :boolean, description: "Whether the source is active", example: true},
        custom_name: %Schema{type: :string, description: "Display name for the source", example: "My Channel"},
        custom_name_locked: %Schema{
          type: :boolean,
          description: "Whether automated metadata refreshes may change the display name",
          example: false
        },
        description: %Schema{
          type: :string,
          nullable: true,
          description: "Source description",
          example: "A collection of videos"
        },
        description_locked: %Schema{
          type: :boolean,
          description: "Whether automated metadata refreshes may change the description",
          example: false
        },
        collection_name: %Schema{
          type: :string,
          nullable: true,
          description: "Original collection name",
          example: "Original Channel Name"
        },
        collection_id: %Schema{
          type: :string,
          nullable: true,
          description: "External collection ID",
          example: "UCxxxxxxxxxxxxxxxxxxx"
        },
        collection_type: %Schema{
          type: :string,
          nullable: true,
          enum: [:channel, :playlist, :video],
          description: "Type of collection",
          example: :channel
        },
        original_url: %Schema{
          type: :string,
          description: "Original source URL",
          example: "https://www.youtube.com/channel/UCxxx"
        },
        output_path_template_override: %Schema{
          type: :string,
          nullable: true,
          description: "Primary output template override"
        },
        output_path_template_shorts_override: %Schema{
          type: :string,
          nullable: true,
          description: "Optional Shorts output template override"
        },
        index_frequency_minutes: %Schema{type: :integer, description: "Indexing frequency in minutes", example: 1440},
        fast_index: %Schema{type: :boolean, description: "Use fast indexing", example: false},
        fast_index_frequency_minutes: %Schema{
          type: :integer,
          minimum: 10,
          description: "Minutes between fast indexing checks"
        },
        player_client: %Schema{
          type: :string,
          nullable: true,
          enum: [
            :web,
            :web_safari,
            :web_embedded,
            :web_music,
            :web_creator,
            :mweb,
            :ios,
            :visionos,
            :android,
            :android_vr,
            :tv,
            :tv_downgraded,
            :tv_simply
          ],
          description: "Optional yt-dlp YouTube player-client override; null uses yt-dlp defaults"
        },
        selection_mode: %Schema{
          type: :string,
          enum: [:all, :manual],
          description: "Whether playlist downloads are automatic or manually selected",
          example: :all
        },
        download_media: %Schema{type: :boolean, description: "Download media items", example: true},
        download_public_media: %Schema{
          type: :boolean,
          description: "Download public and unlisted media",
          example: true
        },
        download_members_only_media: %Schema{
          type: :boolean,
          description: "Download subscriber-only, premium-only, and authentication-required media",
          example: true
        },
        last_indexed_at: %Schema{
          type: :string,
          format: :date_time,
          nullable: true,
          description: "Last indexing timestamp"
        },
        download_cutoff_date: %Schema{
          type: :string,
          format: :date,
          nullable: true,
          description: "Only download media after this date"
        },
        download_cutoff_days: %Schema{
          type: :integer,
          nullable: true,
          description:
            "Rolling window: only download media published within this many days. Mutually exclusive with download_cutoff_date"
        },
        retention_period_days: %Schema{
          type: :integer,
          nullable: true,
          minimum: 0,
          description: "Null inherits profile retention; 0 disables age-based cleanup; positive days override"
        },
        effective_retention_period_days: %Schema{
          type: :integer,
          nullable: true,
          description: "Resolved source/profile age-based period (0 or null means no age-based cleanup)"
        },
        keep_newest_count: %Schema{
          type: :integer,
          nullable: true,
          minimum: 1,
          description:
            "Maximum number of newest videos to keep downloaded or pending for this source. Nil disables the limit."
        },
        title_filter_regex: %Schema{
          type: :string,
          nullable: true,
          description: "Regex to filter media titles"
        },
        description_filter_regex: %Schema{
          type: :string,
          nullable: true,
          description: "Regex to filter media descriptions"
        },
        text_filter_operator: %Schema{
          type: :string,
          enum: ["and", "or"],
          description:
            "With both a title and a description filter: and downloads media that matches both, or media that matches either"
        },
        match_description_hashtags: %Schema{
          type: :boolean,
          description: "When true, the title filter reads the title and the description's hashtags as one text"
        },
        episode_number_regex: %Schema{
          type: :string,
          nullable: true,
          description: "Custom PCRE regex to extract episode numbers from titles for output templates"
        },
        episode_season_block_size: %Schema{
          type: :integer,
          nullable: true,
          minimum: 1,
          maximum: 100_000,
          description: "Number of episodes per season block for title_episode_season (defaults to 100)"
        },
        title_language: %Schema{
          type: :string,
          nullable: true,
          description: "Language code for translated titles",
          example: "en"
        },
        min_duration_seconds: %Schema{type: :integer, nullable: true, description: "Minimum media duration"},
        max_duration_seconds: %Schema{type: :integer, nullable: true, description: "Maximum media duration"},
        owner_channel_id: %Schema{
          type: :string,
          nullable: true,
          readOnly: true,
          description:
            "Channel ID of the source's owner: the playlist owner, the channel itself, or a single video's uploader. Null when YouTube reports no owner (for example a mix)."
        },
        only_owner_uploads: %Schema{
          type: :boolean,
          description: "Only download playlist videos uploaded by owner_channel_id"
        },
        playlist_filter_mode: %Schema{
          type: :string,
          enum: [:exclude, :include],
          default: :exclude,
          description:
            "How excluded_playlist_ids filters a channel source: exclude skips videos in the listed playlists, while include downloads only videos in at least one listed playlist",
          example: :exclude
        },
        excluded_playlist_ids: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description:
            "YouTube playlist IDs selected for a channel source; playlist_filter_mode decides whether matching videos are excluded or included"
        },
        playlist_subfolders: %Schema{
          type: :boolean,
          description:
            "Channel sources only: put new downloads in a subfolder named after the first channel playlist containing the video"
        },
        playlist_files: %Schema{
          type: :boolean,
          description:
            "Channel sources: write an .m3u file for each channel playlist. Playlist sources: write one .m3u file for this playlist. Lists downloaded videos in playlist order"
        },
        version_retention: %Schema{
          type: :string,
          nullable: true,
          enum: ["preserve_original", "keep_best", "keep_protected", nil],
          description:
            "Override of the media profile setting; null inherits it. Saved versions when a watched file is replaced. preserve_original keeps the first download. keep_best keeps a rollback copy only until the replacement commits. keep_protected behaves like keep_best until a version is protected on the media page, then keeps that one. Changing this never alters an existing saved copy."
        },
        watch_window_days: %Schema{
          type: :integer,
          nullable: true,
          minimum: 0,
          maximum: 365,
          description:
            "Watch-window override in days; blank inherits the media profile and 0 disables watching for this source. 1-365 watches the remote item for that many days from its first completed local download, keeping a saved original and holding replacements after a suspected change."
        },
        sponsorblock_mark_categories: %Schema{
          type: :array,
          items: %Schema{type: :string},
          nullable: true,
          description:
            "SponsorBlock chapters to mark for this source; null inherits the media profile list, [] marks nothing for this source, and a non-empty list replaces the profile list. Applies to future downloads, quality upgrades and redownloads; existing files are never re-cut.",
          example: ["intro", "outro"]
        },
        sponsorblock_remove_categories: %Schema{
          type: :array,
          items: %Schema{type: :string},
          nullable: true,
          description:
            "SponsorBlock segments to remove for this source; null inherits the media profile list, [] removes nothing for this source, and a non-empty list replaces the profile list. Applies to future downloads, quality upgrades and redownloads; existing files are never re-cut.",
          example: ["sponsor", "selfpromo"]
        },
        series_directory: %Schema{type: :string, nullable: true, description: "Directory for series organization"},
        nfo_filepath: %Schema{type: :string, nullable: true, description: "Path to NFO file"},
        poster_filepath: %Schema{type: :string, nullable: true, description: "Path to poster image"},
        fanart_filepath: %Schema{type: :string, nullable: true, description: "Path to fanart image"},
        banner_filepath: %Schema{type: :string, nullable: true, description: "Path to banner image"},
        media_profile_id: %Schema{type: :integer, description: "ID of associated media profile"},
        media_profile: %Schema{
          allOf: [MediaProfile],
          description: "Associated media profile"
        },
        inserted_at: %Schema{type: :string, format: :date_time, description: "Creation timestamp"},
        updated_at: %Schema{type: :string, format: :date_time, description: "Last update timestamp"}
      },
      required: [:id, :uuid, :custom_name, :collection_name, :collection_id, :collection_type]
    })
  end

  defmodule MediaItem do
    @moduledoc """
    Schema for a media item.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MediaItem",
      description: "A media item that has been downloaded",
      type: :object,
      properties: %{
        id: %Schema{type: :integer, description: "Internal database ID", example: 1},
        uuid: %Schema{
          type: :string,
          format: :uuid,
          description: "Unique identifier",
          example: "a1b2c3d4-e5f6-7890-abcd-ef1234567890"
        },
        title: %Schema{type: :string, description: "Media title", example: "My Video Title"},
        translated_title: %Schema{
          type: :string,
          nullable: true,
          description: "Channel-provided translated title",
          example: "My Translated Title"
        },
        media_id: %Schema{type: :string, description: "External media ID", example: "youtube_video_id"},
        source_id: %Schema{type: :integer, description: "ID of the source this media belongs to", example: 1},
        availability: %Schema{
          type: :string,
          nullable: true,
          enum: ~w(public unlisted subscriber_only premium_only needs_auth private),
          description: "Availability reported by yt-dlp"
        },
        prevent_download: %Schema{type: :boolean, description: "Whether future downloads are prevented"},
        error_type: %Schema{
          type: :string,
          nullable: true,
          enum: [:transient, :permanent],
          description: "Whether the latest download error may be retried"
        },
        download_prevented_reason: %Schema{
          type: :string,
          nullable: true,
          enum: [:manual, :policy, :error],
          description: "Why future downloads are prevented"
        },
        source: %Schema{
          allOf: [Source],
          description: "The source this media belongs to"
        },
        uploaded_at: %Schema{
          type: :string,
          format: :date_time,
          description: "When the media was originally uploaded",
          example: "2024-01-01T12:00:00Z"
        },
        media_downloaded_at: %Schema{
          type: :string,
          format: :date_time,
          nullable: true,
          description: "When the media was downloaded",
          example: "2024-01-02T10:30:00Z"
        },
        media_filepath: %Schema{
          type: :string,
          nullable: true,
          description: "Path to the downloaded media file",
          example: "/downloads/video.mp4"
        },
        thumbnail_filepath: %Schema{
          type: :string,
          nullable: true,
          description: "Path to the thumbnail file",
          example: "/downloads/thumbnail.jpg"
        },
        metadata_filepath: %Schema{
          type: :string,
          nullable: true,
          description: "Path to the metadata file",
          example: "/downloads/metadata.json"
        },
        nfo_filepath: %Schema{
          type: :string,
          nullable: true,
          description: "Path to the NFO file",
          example: "/downloads/video.nfo"
        },
        subtitle_filepaths: %Schema{
          type: :array,
          nullable: true,
          items: %Schema{type: :string},
          description: "Paths to subtitle files",
          example: ["/downloads/subtitle_en.srt", "/downloads/subtitle_de.srt"]
        },
        watch: %Schema{
          type: :object,
          nullable: true,
          description: "Watch state for this item, present only when a watch is enrolled",
          properties: %{
            started_at: %Schema{type: :string, format: :date_time, nullable: true},
            ends_at: %Schema{type: :string, format: :date_time, nullable: true},
            confirmed_state: %Schema{type: :string, enum: ~w(unchanged suspected confirmed)},
            current_visibility: %Schema{type: :string, nullable: true},
            suspected_kind: %Schema{
              type: :string,
              nullable: true,
              description: "Type of unconfirmed remote difference, if any"
            },
            baseline_upstream_duration_seconds: %Schema{type: :integer, nullable: true},
            current_upstream_duration_seconds: %Schema{type: :integer, nullable: true},
            last_success_at: %Schema{type: :string, format: :date_time, nullable: true},
            last_error_at: %Schema{type: :string, format: :date_time, nullable: true},
            hold_reason: %Schema{type: :string, nullable: true},
            archive_state: %Schema{type: :string, enum: ~w(none preparing published needs_recovery)},
            saved_original_available: %Schema{type: :boolean}
          }
        },
        inserted_at: %Schema{type: :string, format: :date_time, description: "Creation timestamp"},
        updated_at: %Schema{type: :string, format: :date_time, description: "Last update timestamp"}
      },
      required: [:id, :uuid, :title, :media_id, :source_id]
    })
  end

  defmodule RecentDownloadsResponse do
    @moduledoc """
    Schema for recent downloads response.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RecentDownloadsResponse",
      description: "Response containing a list of recently downloaded media items",
      type: :object,
      properties: %{
        data: %Schema{
          type: :array,
          items: MediaItem,
          description: "List of recently downloaded media items"
        }
      },
      required: [:data]
    })
  end

  defmodule SourcesListResponse do
    @moduledoc """
    Schema for listing sources response.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SourcesListResponse",
      description: "Response containing a list of sources",
      type: :object,
      properties: %{
        data: %Schema{
          type: :array,
          items: Source,
          description: "List of sources"
        }
      },
      required: [:data]
    })
  end

  defmodule CreateSourceRequest do
    @moduledoc """
    Schema for creating a new source.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CreateSourceRequest",
      description: "Request body for creating a new source",
      type: :object,
      properties: %{
        source: %Schema{
          type: :object,
          properties: %{
            original_url: %Schema{
              type: :string,
              description: "YouTube channel, playlist, or single video URL (required for creation)",
              example: "https://www.youtube.com/channel/UCxxx"
            },
            media_profile_id: %Schema{
              type: :integer,
              description: "Media profile ID (required for creation)",
              example: 1
            },
            custom_name: %Schema{
              type: :string,
              description: "Custom display name (optional, defaults to collection name)"
            },
            description: %Schema{type: :string, description: "Source description"},
            version_retention: %Schema{
              type: :string,
              nullable: true,
              enum: ["preserve_original", "keep_best", "keep_protected", nil],
              description:
                "Override of the media profile setting; null inherits it. Saved versions when a watched file is replaced. preserve_original keeps the first download. keep_best keeps a rollback copy only until the replacement commits. keep_protected behaves like keep_best until a version is protected on the media page, then keeps that one. Changing this never alters an existing saved copy."
            },
            watch_window_days: %Schema{
              type: :integer,
              nullable: true,
              minimum: 0,
              maximum: 365,
              description:
                "Watch-window override in days; blank inherits the media profile and 0 disables watching for this source. 1-365 watches the remote item for that many days from its first completed local download, keeping a saved original and holding replacements after a suspected change."
            },
            sponsorblock_mark_categories: %Schema{
              type: :array,
              items: %Schema{type: :string},
              nullable: true,
              description:
                "SponsorBlock chapters to mark for this source; null inherits the media profile list, [] marks nothing for this source, and a non-empty list replaces the profile list. Applies to future downloads, quality upgrades and redownloads; existing files are never re-cut."
            },
            sponsorblock_remove_categories: %Schema{
              type: :array,
              items: %Schema{type: :string},
              nullable: true,
              description:
                "SponsorBlock segments to remove for this source; null inherits the media profile list, [] removes nothing for this source, and a non-empty list replaces the profile list. Applies to future downloads, quality upgrades and redownloads; existing files are never re-cut."
            },
            enabled: %Schema{type: :boolean, description: "Whether the source is active", default: true},
            download_media: %Schema{type: :boolean, description: "Download media items", default: true},
            download_public_media: %Schema{
              type: :boolean,
              description: "Download public and unlisted media",
              default: true
            },
            download_members_only_media: %Schema{
              type: :boolean,
              description:
                "Download subscriber-only, premium-only, and authentication-required media. These usually need cookies.",
              default: false
            },
            fast_index: %Schema{type: :boolean, description: "Use fast indexing", default: false},
            fast_index_frequency_minutes: %Schema{
              type: :integer,
              minimum: 10,
              description: "Minutes between fast indexing checks"
            },
            player_client: %Schema{
              type: :string,
              nullable: true,
              enum: [
                :web,
                :web_safari,
                :web_embedded,
                :web_music,
                :web_creator,
                :mweb,
                :ios,
                :visionos,
                :android,
                :android_vr,
                :tv,
                :tv_downgraded,
                :tv_simply
              ],
              description: "Optional yt-dlp YouTube player-client override; null uses yt-dlp defaults"
            },
            delay_automatic_download: %Schema{
              type: :boolean,
              description: "For playlist sources, index first and wait for a manual item selection before downloading",
              default: false
            },
            index_frequency_minutes: %Schema{
              type: :integer,
              description: "Indexing frequency in minutes",
              default: 1440
            },
            download_cutoff_date: %Schema{
              type: :string,
              format: :date,
              description: "Only download media after this date (YYYY-MM-DD)"
            },
            download_cutoff_days: %Schema{
              type: :integer,
              nullable: true,
              description:
                "Rolling window: only download media published within this many days. Mutually exclusive with download_cutoff_date"
            },
            retention_period_days: %Schema{
              type: :integer,
              nullable: true,
              minimum: 0,
              description: "Null inherits profile retention; 0 disables age-based cleanup; positive days override"
            },
            keep_newest_count: %Schema{
              type: :integer,
              nullable: true,
              minimum: 1,
              description: "Maximum number of newest videos to keep downloaded or pending for this source"
            },
            title_filter_regex: %Schema{
              type: :string,
              description: "Regex to filter media titles"
            },
            description_filter_regex: %Schema{
              type: :string,
              description: "Regex to filter media descriptions"
            },
            text_filter_operator: %Schema{
              type: :string,
              enum: ["and", "or"],
              description:
                "With both a title and a description filter: and downloads media that matches both, or media that matches either"
            },
            match_description_hashtags: %Schema{
              type: :boolean,
              description: "When true, the title filter reads the title and the description's hashtags as one text"
            },
            episode_number_regex: %Schema{
              type: :string,
              nullable: true,
              description: "Custom PCRE regex to extract episode numbers from titles for output templates"
            },
            episode_season_block_size: %Schema{
              type: :integer,
              nullable: true,
              minimum: 1,
              maximum: 100_000,
              description: "Number of episodes per season block for title_episode_season (defaults to 100)"
            },
            title_language: %Schema{
              type: :string,
              nullable: true,
              description: "Language code for translated titles",
              example: "en"
            },
            download_subdirectory: %Schema{
              type: :string,
              description: "Relative folder under the media root for this source"
            },
            min_duration_seconds: %Schema{type: :integer, description: "Minimum media duration in seconds"},
            max_duration_seconds: %Schema{type: :integer, description: "Maximum media duration in seconds"},
            only_owner_uploads: %Schema{
              type: :boolean,
              description: "Only download playlist videos uploaded by owner_channel_id"
            },
            playlist_filter_mode: %Schema{
              type: :string,
              enum: [:exclude, :include],
              default: :exclude,
              description:
                "How excluded_playlist_ids filters a channel source: exclude skips videos in the listed playlists, while include downloads only videos in at least one listed playlist"
            },
            excluded_playlist_ids: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description:
                "YouTube playlist IDs selected for a channel source; playlist_filter_mode decides whether matching videos are excluded or included"
            },
            playlist_subfolders: %Schema{
              type: :boolean,
              description:
                "Channel sources only: put new downloads in a subfolder named after the first channel playlist containing the video"
            },
            playlist_files: %Schema{
              type: :boolean,
              description:
                "Channel sources: write an .m3u file for each channel playlist. Playlist sources: write one .m3u file for this playlist. Lists downloaded videos in playlist order"
            },
            output_path_template_shorts_override: %Schema{
              type: :string,
              nullable: true,
              description:
                "Optional Shorts template override; blank uses the profile Shorts template, then the primary template"
            },
            output_path_template_override: %Schema{
              type: :string,
              description: "Override the media profile's output path template"
            }
          },
          required: [:original_url, :media_profile_id]
        }
      },
      required: [:source]
    })
  end

  defmodule UpdateSourceRequest do
    @moduledoc """
    Schema for updating an existing source.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UpdateSourceRequest",
      description: "Request body for updating a source",
      type: :object,
      properties: %{
        source: %Schema{
          type: :object,
          properties: %{
            custom_name: %Schema{type: :string, description: "Custom display name"},
            custom_name_locked: %Schema{
              type: :boolean,
              description: "Prevent automated metadata refreshes from changing the display name"
            },
            description: %Schema{type: :string, description: "Source description"},
            version_retention: %Schema{
              type: :string,
              nullable: true,
              enum: ["preserve_original", "keep_best", "keep_protected", nil],
              description:
                "Override of the media profile setting; null inherits it. Saved versions when a watched file is replaced. preserve_original keeps the first download. keep_best keeps a rollback copy only until the replacement commits. keep_protected behaves like keep_best until a version is protected on the media page, then keeps that one. Changing this never alters an existing saved copy."
            },
            watch_window_days: %Schema{
              type: :integer,
              nullable: true,
              minimum: 0,
              maximum: 365,
              description:
                "Watch-window override in days; blank inherits the media profile and 0 disables watching for this source. 1-365 watches the remote item for that many days from its first completed local download, keeping a saved original and holding replacements after a suspected change."
            },
            sponsorblock_mark_categories: %Schema{
              type: :array,
              items: %Schema{type: :string},
              nullable: true,
              description:
                "SponsorBlock chapters to mark for this source; null inherits the media profile list, [] marks nothing for this source, and a non-empty list replaces the profile list. Applies to future downloads, quality upgrades and redownloads; existing files are never re-cut."
            },
            sponsorblock_remove_categories: %Schema{
              type: :array,
              items: %Schema{type: :string},
              nullable: true,
              description:
                "SponsorBlock segments to remove for this source; null inherits the media profile list, [] removes nothing for this source, and a non-empty list replaces the profile list. Applies to future downloads, quality upgrades and redownloads; existing files are never re-cut."
            },
            description_locked: %Schema{
              type: :boolean,
              description: "Prevent automated metadata refreshes from changing the description"
            },
            enabled: %Schema{type: :boolean, description: "Whether the source is active"},
            download_media: %Schema{type: :boolean, description: "Download media items"},
            download_public_media: %Schema{type: :boolean, description: "Download public and unlisted media"},
            download_members_only_media: %Schema{
              type: :boolean,
              description: "Download subscriber-only, premium-only, and authentication-required media"
            },
            fast_index: %Schema{type: :boolean, description: "Use fast indexing"},
            fast_index_frequency_minutes: %Schema{
              type: :integer,
              minimum: 10,
              description: "Minutes between fast indexing checks"
            },
            player_client: %Schema{
              type: :string,
              nullable: true,
              enum: [
                :web,
                :web_safari,
                :web_embedded,
                :web_music,
                :web_creator,
                :mweb,
                :ios,
                :visionos,
                :android,
                :android_vr,
                :tv,
                :tv_downgraded,
                :tv_simply
              ],
              description: "Optional yt-dlp YouTube player-client override; null uses yt-dlp defaults"
            },
            index_frequency_minutes: %Schema{type: :integer, description: "Indexing frequency in minutes"},
            download_cutoff_date: %Schema{
              type: :string,
              format: :date,
              description: "Only download media after this date"
            },
            download_cutoff_days: %Schema{
              type: :integer,
              nullable: true,
              description:
                "Rolling window: only download media published within this many days. Mutually exclusive with download_cutoff_date"
            },
            retention_period_days: %Schema{
              type: :integer,
              nullable: true,
              minimum: 0,
              description: "Null inherits profile retention; 0 disables age-based cleanup; positive days override"
            },
            keep_newest_count: %Schema{
              type: :integer,
              nullable: true,
              minimum: 1,
              description: "Maximum number of newest videos to keep downloaded or pending for this source"
            },
            title_filter_regex: %Schema{
              type: :string,
              description: "Regex to filter media titles"
            },
            description_filter_regex: %Schema{
              type: :string,
              description: "Regex to filter media descriptions"
            },
            text_filter_operator: %Schema{
              type: :string,
              enum: ["and", "or"],
              description:
                "With both a title and a description filter: and downloads media that matches both, or media that matches either"
            },
            match_description_hashtags: %Schema{
              type: :boolean,
              description: "When true, the title filter reads the title and the description's hashtags as one text"
            },
            episode_number_regex: %Schema{
              type: :string,
              nullable: true,
              description: "Custom PCRE regex to extract episode numbers from titles for output templates"
            },
            episode_season_block_size: %Schema{
              type: :integer,
              nullable: true,
              minimum: 1,
              maximum: 100_000,
              description: "Number of episodes per season block for title_episode_season (defaults to 100)"
            },
            title_language: %Schema{
              type: :string,
              nullable: true,
              description: "Language code for translated titles",
              example: "en"
            },
            download_subdirectory: %Schema{
              type: :string,
              description: "Relative folder under the media root for this source"
            },
            min_duration_seconds: %Schema{type: :integer, description: "Minimum media duration in seconds"},
            max_duration_seconds: %Schema{type: :integer, description: "Maximum media duration in seconds"},
            only_owner_uploads: %Schema{
              type: :boolean,
              description: "Only download playlist videos uploaded by owner_channel_id"
            },
            playlist_filter_mode: %Schema{
              type: :string,
              enum: [:exclude, :include],
              default: :exclude,
              description:
                "How excluded_playlist_ids filters a channel source: exclude skips videos in the listed playlists, while include downloads only videos in at least one listed playlist"
            },
            excluded_playlist_ids: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description:
                "YouTube playlist IDs selected for a channel source; playlist_filter_mode decides whether matching videos are excluded or included"
            },
            playlist_subfolders: %Schema{
              type: :boolean,
              description:
                "Channel sources only: put new downloads in a subfolder named after the first channel playlist containing the video"
            },
            playlist_files: %Schema{
              type: :boolean,
              description:
                "Channel sources: write an .m3u file for each channel playlist. Playlist sources: write one .m3u file for this playlist. Lists downloaded videos in playlist order"
            },
            output_path_template_shorts_override: %Schema{
              type: :string,
              nullable: true,
              description:
                "Optional Shorts template override; blank uses the profile Shorts template, then the primary template"
            },
            output_path_template_override: %Schema{
              type: :string,
              description: "Override the media profile's output path template"
            },
            media_profile_id: %Schema{type: :integer, description: "Media profile ID"}
          }
        }
      },
      required: [:source]
    })
  end

  defmodule MediaProfilesListResponse do
    @moduledoc """
    Schema for listing media profiles response.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MediaProfilesListResponse",
      description: "Response containing a list of media profiles",
      type: :object,
      properties: %{
        data: %Schema{
          type: :array,
          items: MediaProfile,
          description: "List of media profiles"
        }
      },
      required: [:data]
    })
  end

  defmodule CreateMediaProfileRequest do
    @moduledoc """
    Schema for creating a new media profile.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CreateMediaProfileRequest",
      description: "Request body for creating a new media profile",
      type: :object,
      properties: %{
        media_profile: %Schema{
          type: :object,
          properties: %{
            name: %Schema{type: :string, description: "Profile name (required)", example: "HD Videos"},
            version_retention: %Schema{
              type: :string,
              enum: ["preserve_original", "keep_best", "keep_protected"],
              default: "preserve_original",
              description:
                "Saved versions when a watched file is replaced. preserve_original keeps the first download. keep_best keeps a rollback copy only until the replacement commits. keep_protected behaves like keep_best until a version is protected on the media page, then keeps that one. Changing this never alters an existing saved copy."
            },
            watch_window_days: %Schema{
              type: :integer,
              minimum: 0,
              maximum: 365,
              description:
                "Watch window in days, counted from an item's first completed local download. 0 disables watching. 1-365 watches the remote item for that many days, keeps a saved original before any replacement, and blocks replacement after a suspected remote change until a second matching check.",
              example: 0
            },
            output_path_template_shorts: %Schema{
              type: :string,
              nullable: true,
              description: "Optional YouTube Shorts output template; blank uses the primary template"
            },
            output_path_template: %Schema{
              type: :string,
              description: "Template for output file paths (required)",
              example: "/{{ source_custom_name }}/{{ title }} [{{ id }}].{{ ext }}"
            },
            download_subs: %Schema{type: :boolean, description: "Download subtitles", default: false},
            download_auto_subs: %Schema{
              type: :boolean,
              description: "Download auto-generated subtitles",
              default: false
            },
            embed_subs: %Schema{type: :boolean, description: "Embed subtitles into media file", default: false},
            sub_langs: %Schema{type: :string, description: "Subtitle languages", default: "en"},
            download_thumbnail: %Schema{type: :boolean, description: "Download thumbnail", default: true},
            embed_thumbnail: %Schema{type: :boolean, description: "Embed thumbnail into media file", default: true},
            thumbnail_format: %Schema{
              type: :string,
              enum: [:jpg, :webp, :native],
              description: "Output format for downloaded and embedded thumbnails",
              default: :jpg
            },
            download_source_images: %Schema{type: :boolean, description: "Download source images", default: false},
            download_metadata: %Schema{type: :boolean, description: "Download metadata", default: true},
            embed_metadata: %Schema{type: :boolean, description: "Embed metadata into media file", default: true},
            download_nfo: %Schema{type: :boolean, description: "Download NFO file", default: false},
            sponsorblock_accurate_cuts: %Schema{
              type: :boolean,
              description: "Re-encode MP4 video to H.264 and AAC when removing SponsorBlock segments"
            },
            sponsorblock_behaviour: %Schema{
              type: :string,
              enum: [:disabled, :mark, :remove],
              description: "SponsorBlock behavior",
              default: :disabled
            },
            sponsorblock_categories: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description: "SponsorBlock categories",
              default: []
            },
            shorts_behaviour: %Schema{
              type: :string,
              enum: [:include, :exclude, :only],
              description: "Shorts handling behavior",
              default: :include
            },
            livestream_behaviour: %Schema{
              type: :string,
              enum: [:include, :exclude, :only],
              description: "Livestream handling behavior",
              default: :include
            },
            audio_track: %Schema{type: :string, description: "Preferred audio track"},
            prefer_hdr: %Schema{
              type: :boolean,
              description: "Prefer HDR video formats ahead of codec preferences at the selected resolution",
              default: false
            },
            preferred_resolution: %Schema{
              type: :string,
              enum: [:"4320p", :"2160p", :"1440p", :"1080p", :"720p", :"480p", :"360p", :audio],
              description: "Preferred video resolution",
              default: :"1080p"
            },
            media_container: %Schema{type: :string, description: "Media container format", default: "mp4"},
            video_codec_preference: %Schema{
              type: :string,
              nullable: true,
              description: "Comma-separated video codec preference in priority order. Null follows the global setting.",
              example: "av1,vp9"
            },
            audio_codec_preference: %Schema{
              type: :string,
              nullable: true,
              description: "Comma-separated audio codec preference in priority order. Null follows the global setting.",
              example: "opus,m4a"
            },
            redownload_delay_days: %Schema{type: :integer, description: "Delay before redownloading"},
            quality_check_delay_minutes: %Schema{
              type: :integer,
              nullable: true,
              minimum: 0,
              maximum: 2880,
              description:
                "Minutes after a fresh download to check once for a better version; null or 0 turns the check off"
            },
            retention_period_days: %Schema{
              type: :integer,
              nullable: true,
              minimum: 1,
              description: "Default age-based retention for inheriting sources; null disables default"
            }
          },
          required: [:name, :output_path_template]
        }
      },
      required: [:media_profile]
    })
  end

  defmodule UpdateMediaProfileRequest do
    @moduledoc """
    Schema for updating an existing media profile.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UpdateMediaProfileRequest",
      description: "Request body for updating a media profile",
      type: :object,
      properties: %{
        media_profile: %Schema{
          type: :object,
          properties: %{
            name: %Schema{type: :string, description: "Profile name"},
            version_retention: %Schema{
              type: :string,
              enum: ["preserve_original", "keep_best", "keep_protected"],
              description:
                "Saved versions when a watched file is replaced. preserve_original keeps the first download. keep_best keeps a rollback copy only until the replacement commits. keep_protected behaves like keep_best until a version is protected on the media page, then keeps that one. Changing this never alters an existing saved copy."
            },
            watch_window_days: %Schema{
              type: :integer,
              minimum: 0,
              maximum: 365,
              description:
                "Watch window in days, counted from an item's first completed local download. 0 disables watching. 1-365 watches the remote item for that many days, keeps a saved original before any replacement, and blocks replacement after a suspected remote change until a second matching check."
            },
            output_path_template_shorts: %Schema{
              type: :string,
              nullable: true,
              description: "Optional YouTube Shorts output template; blank uses the primary template"
            },
            output_path_template: %Schema{type: :string, description: "Template for output file paths"},
            download_subs: %Schema{type: :boolean, description: "Download subtitles"},
            download_auto_subs: %Schema{type: :boolean, description: "Download auto-generated subtitles"},
            embed_subs: %Schema{type: :boolean, description: "Embed subtitles into media file"},
            sub_langs: %Schema{type: :string, description: "Subtitle languages"},
            download_thumbnail: %Schema{type: :boolean, description: "Download thumbnail"},
            embed_thumbnail: %Schema{type: :boolean, description: "Embed thumbnail into media file"},
            thumbnail_format: %Schema{
              type: :string,
              enum: [:jpg, :webp, :native],
              description: "Output format for downloaded and embedded thumbnails"
            },
            download_source_images: %Schema{type: :boolean, description: "Download source images"},
            download_metadata: %Schema{type: :boolean, description: "Download metadata"},
            embed_metadata: %Schema{type: :boolean, description: "Embed metadata into media file"},
            download_nfo: %Schema{type: :boolean, description: "Download NFO file"},
            sponsorblock_accurate_cuts: %Schema{
              type: :boolean,
              description: "Re-encode MP4 video to H.264 and AAC when removing SponsorBlock segments"
            },
            sponsorblock_behaviour: %Schema{
              type: :string,
              enum: [:disabled, :mark, :remove],
              description: "SponsorBlock behavior"
            },
            sponsorblock_categories: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description: "SponsorBlock categories"
            },
            shorts_behaviour: %Schema{
              type: :string,
              enum: [:include, :exclude, :only],
              description: "Shorts handling behavior"
            },
            livestream_behaviour: %Schema{
              type: :string,
              enum: [:include, :exclude, :only],
              description: "Livestream handling behavior"
            },
            audio_track: %Schema{type: :string, description: "Preferred audio track"},
            prefer_hdr: %Schema{
              type: :boolean,
              description: "Prefer HDR video formats ahead of codec preferences at the selected resolution"
            },
            preferred_resolution: %Schema{
              type: :string,
              enum: [:"4320p", :"2160p", :"1440p", :"1080p", :"720p", :"480p", :"360p", :audio],
              description: "Preferred video resolution"
            },
            media_container: %Schema{type: :string, description: "Media container format"},
            video_codec_preference: %Schema{
              type: :string,
              nullable: true,
              description: "Comma-separated video codec preference in priority order. Null follows the global setting.",
              example: "av1,vp9"
            },
            audio_codec_preference: %Schema{
              type: :string,
              nullable: true,
              description: "Comma-separated audio codec preference in priority order. Null follows the global setting.",
              example: "opus,m4a"
            },
            redownload_delay_days: %Schema{type: :integer, description: "Delay before redownloading"},
            quality_check_delay_minutes: %Schema{
              type: :integer,
              nullable: true,
              minimum: 0,
              maximum: 2880,
              description:
                "Minutes after a fresh download to check once for a better version; null or 0 turns the check off"
            },
            retention_period_days: %Schema{
              type: :integer,
              nullable: true,
              minimum: 1,
              description: "Default age-based retention for inheriting sources; null disables default"
            }
          }
        }
      },
      required: [:media_profile]
    })
  end

  defmodule MediaItemsListResponse do
    @moduledoc """
    Schema for listing media items response.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MediaItemsListResponse",
      description: "Response containing a list of media items",
      type: :object,
      properties: %{
        data: %Schema{
          type: :array,
          items: MediaItem,
          description: "List of media items"
        }
      },
      required: [:data]
    })
  end

  defmodule SearchResponse do
    @moduledoc """
    Schema for search response.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SearchResponse",
      description: "Response containing search results",
      type: :object,
      properties: %{
        data: %Schema{
          type: :array,
          items: MediaItem,
          description: "List of media items matching the search"
        },
        query: %Schema{
          type: :string,
          description: "The search query that was executed"
        }
      },
      required: [:data, :query]
    })
  end

  defmodule Task do
    @moduledoc """
    Schema for a task (Oban job).
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "Task",
      description: "A background task/job",
      type: :object,
      properties: %{
        id: %Schema{type: :integer, description: "Task ID", example: 1},
        job_id: %Schema{type: :integer, description: "Oban job ID", example: 123},
        source_id: %Schema{type: :integer, description: "Associated source ID"},
        media_item_id: %Schema{type: :integer, description: "Associated media item ID"},
        worker: %Schema{
          type: :string,
          description: "Worker module name",
          example: "Pinchflat.Downloading.MediaDownloadWorker"
        },
        state: %Schema{
          type: :string,
          enum: [:available, :scheduled, :executing, :retryable, :completed, :discarded, :cancelled],
          description: "Job state"
        },
        args: %Schema{type: :object, description: "Job arguments"},
        errors: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "Job errors"
        },
        progress_percent: %Schema{
          type: :number,
          format: :float,
          nullable: true,
          description: "Download progress percent"
        },
        progress_status: %Schema{
          type: :string,
          nullable: true,
          description: "Download or full indexing progress status"
        },
        progress_downloaded_bytes: %Schema{
          type: :integer,
          nullable: true,
          description: "Downloaded bytes reported by yt-dlp"
        },
        progress_total_bytes: %Schema{
          type: :integer,
          nullable: true,
          description: "Total bytes reported by yt-dlp"
        },
        progress_eta_seconds: %Schema{
          type: :integer,
          nullable: true,
          description: "Estimated remaining time in seconds"
        },
        progress_speed_bytes_per_second: %Schema{
          type: :integer,
          nullable: true,
          description: "Current download speed in bytes per second"
        },
        attempt: %Schema{type: :integer, description: "Current attempt number"},
        max_attempts: %Schema{type: :integer, description: "Maximum attempts"},
        inserted_at: %Schema{type: :string, format: :date_time, description: "Creation timestamp"},
        scheduled_at: %Schema{type: :string, format: :date_time, description: "Scheduled execution time"},
        attempted_at: %Schema{type: :string, format: :date_time, description: "Last attempt time"},
        completed_at: %Schema{type: :string, format: :date_time, description: "Completion time"}
      },
      required: [:id, :job_id, :worker, :state]
    })
  end

  defmodule TasksListResponse do
    @moduledoc """
    Schema for listing tasks response.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TasksListResponse",
      description: "Response containing a list of tasks",
      type: :object,
      properties: %{
        data: %Schema{
          type: :array,
          items: Task,
          description: "List of tasks"
        }
      },
      required: [:data]
    })
  end

  defmodule StatsResponse do
    @moduledoc """
    Schema for statistics response.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "StatsResponse",
      description: "Response containing application statistics",
      type: :object,
      properties: %{
        media_profile_count: %Schema{type: :integer, description: "Number of media profiles", example: 5},
        source_count: %Schema{type: :integer, description: "Number of sources", example: 12},
        media_item_count: %Schema{type: :integer, description: "Number of downloaded media items", example: 1234},
        total_download_size_bytes: %Schema{
          type: :integer,
          description: "Total size of downloaded media in bytes",
          example: 104_857_600
        },
        pending_media_count: %Schema{
          type: :integer,
          description: "Media items not downloaded yet that the source rules allow",
          example: 42
        },
        failed_media_count: %Schema{
          type: :integer,
          description: "Media items not downloaded that have a download error",
          example: 3
        },
        downloaded_last_24_hours_count: %Schema{
          type: :integer,
          description: "Media items downloaded in the last 24 hours",
          example: 7
        },
        downloaded_last_7_days_count: %Schema{
          type: :integer,
          description: "Media items downloaded in the last 7 days",
          example: 61
        },
        enabled_source_count: %Schema{type: :integer, description: "Number of enabled sources", example: 10},
        running_download_count: %Schema{type: :integer, description: "Download jobs running now", example: 2}
      },
      required: [
        :media_profile_count,
        :source_count,
        :media_item_count,
        :total_download_size_bytes,
        :pending_media_count,
        :failed_media_count,
        :downloaded_last_24_hours_count,
        :downloaded_last_7_days_count,
        :enabled_source_count,
        :running_download_count
      ]
    })
  end

  defmodule ActionResponse do
    @moduledoc """
    Schema for action response (e.g., triggering downloads).
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ActionResponse",
      description: "Response from triggering an action",
      type: :object,
      properties: %{
        message: %Schema{type: :string, description: "Success message", example: "Action completed successfully"}
      },
      required: [:message]
    })
  end

  defmodule NotFoundResponse do
    @moduledoc """
    Schema for 404 not found responses.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "NotFoundResponse",
      description: "Resource not found error",
      type: :object,
      properties: %{
        error: %Schema{type: :string, description: "Error message", example: "Not found"}
      }
    })
  end

  defmodule ActionErrorResponse do
    @moduledoc "An action could not be queued."
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ActionErrorResponse",
      type: :object,
      properties: %{error: %Schema{type: :string}},
      required: [:error]
    })
  end

  defmodule ValidationErrorResponse do
    @moduledoc """
    Schema for 422 validation error responses.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ValidationErrorResponse",
      description: "Validation error response",
      type: :object,
      properties: %{
        errors: %Schema{
          type: :object,
          description: "Validation errors by field",
          additionalProperties: %Schema{
            type: :array,
            items: %Schema{type: :string}
          },
          example: %{"name" => ["can't be blank"]}
        }
      },
      required: [:errors]
    })
  end

  defmodule ShareIntakeRequest do
    @moduledoc """
    Schema for single-video share intake request.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ShareIntakeRequest",
      description: "Request body for submitting a single YouTube video URL via share token",
      type: :object,
      properties: %{
        url: %Schema{
          type: :string,
          description: "Canonical YouTube video URL (watch, shorts, live, youtu.be)",
          example: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        }
      },
      required: [:url]
    })
  end

  defmodule ShareIntakeResponse do
    @moduledoc """
    Schema for successful share intake response.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ShareIntakeResponse",
      description: "Response indicating the video was accepted and queued for download",
      type: :object,
      properties: %{
        status: %Schema{
          type: :string,
          enum: ["queued", "queued_paused", "indexing"],
          description: "Queue status of the accepted item",
          example: "queued"
        },
        video_id: %Schema{type: :string, description: "11-character YouTube video ID", example: "dQw4w9WgXcQ"},
        canonical_url: %Schema{
          type: :string,
          description: "Canonical HTTPS watch URL",
          example: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        },
        media_profile_id: %Schema{
          type: :integer,
          description: "ID of the media profile bound to the token",
          example: 1
        },
        message: %Schema{
          type: :string,
          description: "Human-readable status message",
          example: "Video queued for download"
        }
      },
      required: [:status, :video_id, :canonical_url, :media_profile_id]
    })
  end

  defmodule ShareIntakeErrorResponse do
    @moduledoc """
    Schema for share intake error response.
    """

    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ShareIntakeErrorResponse",
      description: "Response indicating share intake was rejected or failed",
      type: :object,
      properties: %{
        error: %Schema{
          type: :string,
          description: "Error classification code",
          example: "unauthorized"
        },
        message: %Schema{
          type: :string,
          description: "Human-readable error explanation",
          example: "Invalid authorization token"
        },
        reason: %Schema{type: :string, description: "Detailed policy or rejection reason", example: "source_disabled"},
        retry_after: %Schema{type: :integer, description: "Retry delay in seconds when rate limited", example: 45}
      },
      required: [:error, :message]
    })
  end
end
