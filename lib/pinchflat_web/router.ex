defmodule PinchflatWeb.Router do
  use PinchflatWeb, :router
  import PinchflatWeb.Plugs
  import Phoenix.LiveDashboard.Router

  # IMPORTANT: `strip_trailing_extension` in endpoint.ex removes
  # the extension from the path
  pipeline :browser do
    plug :browser_basic_auth
    plug :accepts, ["html", "json"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {PinchflatWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :allow_iframe_embed
    plug :require_sso_auth
    plug PinchflatWeb.Plugs.PostgresMigrationGate
    plug :require_migration_review
  end

  # Session-enabled pipeline for the SSO login/authorize/callback routes.
  # It intentionally omits require_sso_auth so users can reach the login
  # page when the browser pipeline is SSO-gated.
  pipeline :auth do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {PinchflatWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug :hold_migration_api_writes
    plug OpenApiSpex.Plug.PutApiSpec, module: PinchflatWeb.ApiSpec
  end

  pipeline :management_api do
    plug :management_api_auth
  end

  pipeline :stats_api do
    plug :stats_api_auth
  end

  scope "/", PinchflatWeb do
    pipe_through [:maybe_basic_auth, :token_protected_route]

    # has to match before /sources/:id
    get "/sources/opml", Podcasts.PodcastController, :opml_feed
  end

  # Routes in here _may not be_ protected by basic auth. This is necessary for
  # media streaming to work for RSS podcast feeds.
  scope "/", PinchflatWeb do
    pipe_through :maybe_basic_auth

    get "/sources/:uuid/feed", Podcasts.PodcastController, :rss_feed
    get "/sources/:uuid/feed_image", Podcasts.PodcastController, :feed_image
    get "/media/:uuid/episode_image", Podcasts.PodcastController, :episode_image

    get "/media/:uuid/stream", MediaItems.MediaItemController, :stream
  end

  scope "/auth", PinchflatWeb do
    pipe_through :auth

    get "/login", AuthController, :login
    get "/oidc/request", AuthController, :request
    get "/oidc/callback", AuthController, :callback
    delete "/logout", AuthController, :logout
  end

  scope "/", PinchflatWeb do
    pipe_through :browser

    get "/", Pages.PageController, :home
    get "/activity", Pages.PageController, :activity
    post "/migration/confirm_review", Pages.PageController, :confirm_migration_review
    post "/migration/rescan", Pages.PageController, :rescan_migration_review
    get "/discovery", DiscoveryController, :index
    get "/share", PwaController, :share

    post "/sources/cookies/upload", Sources.SourceController, :upload_cookies
    post "/sources/cookies/save", Sources.SourceController, :save_cookies
    post "/sources/channel_playlists", Sources.SourceController, :channel_playlists
    post "/sources/title_filter/test", Sources.SourceController, :test_title_filter
    get "/sources/title_filters", Sources.SourceController, :list_title_filters
    post "/sources/title_filters", Sources.SourceController, :create_title_filter
    put "/sources/title_filters/:id", Sources.SourceController, :update_title_filter
    delete "/sources/title_filters/:id", Sources.SourceController, :delete_title_filter
    get "/sources/import", Sources.SourceController, :import_new
    post "/sources/import", Sources.SourceController, :import_create
    get "/sources/archived/new", Sources.SourceController, :new_archived
    post "/sources/archived", Sources.SourceController, :create_archived
    get "/sources/:id/import_downloads", Sources.LocalImportController, :new
    post "/sources/:id/import_downloads/preview", Sources.LocalImportController, :preview
    post "/sources/:id/import_downloads/apply", Sources.LocalImportController, :apply

    resources "/media_profiles", MediaProfiles.MediaProfileController
    post "/media_profiles/:id/set_default", MediaProfiles.MediaProfileController, :set_default
    resources "/search", Searches.SearchController, only: [:show], singleton: true
    get "/browse", BrowseController, :index
    get "/other_websites", OtherSitesController, :index

    resources "/settings", Settings.SettingController, only: [:show, :update], singleton: true
    post "/settings/resume_downloads", Settings.SettingController, :resume_downloads
    post "/settings/backups", Settings.BackupController, :create
    get "/settings/backups/*filename", Settings.BackupController, :download
    get "/backups", Settings.BackupController, :index
    put "/backups/retention", Settings.BackupController, :update
    post "/backups", Settings.BackupController, :create
    get "/backups/*filename", Settings.BackupController, :download
    get "/settings/cookies", Settings.SettingController, :download_cookies
    get "/download_logs", Settings.SettingController, :download_logs

    get "/reconciliation", Settings.ReconciliationController, :show
    get "/reconciliation/duplicates", Settings.ReconciliationController, :duplicates
    post "/reconciliation", Settings.ReconciliationController, :build
    post "/reconciliation/apply/:plan_id", Settings.ReconciliationController, :apply

    get "/postgres_migration", PostgresMigrationController, :show
    post "/postgres_migration/start", PostgresMigrationController, :start
    post "/postgres_migration/complete", PostgresMigrationController, :complete

    get "/diagnostics", Settings.DiagnosticsController, :show
    post "/diagnostics/test_po_token_provider", Settings.DiagnosticsController, :test_po_token_provider
    post "/diagnostics/reset_retryable_jobs", Settings.DiagnosticsController, :reset_retryable_jobs
    post "/diagnostics/reset_discarded_jobs", Settings.DiagnosticsController, :reset_discarded_jobs
    post "/diagnostics/reset_job/:id", Settings.DiagnosticsController, :reset_job
    post "/diagnostics/requeue_job/:id", Settings.DiagnosticsController, :requeue_job
    post "/diagnostics/delete_job/:id", Settings.DiagnosticsController, :delete_job
    post "/diagnostics/vacuum_database", Settings.DiagnosticsController, :vacuum_database
    post "/diagnostics/toggle_scheduled_compaction", Settings.DiagnosticsController, :toggle_scheduled_compaction

    post "/sources/pause_selected", Sources.SourceController, :pause_selected
    post "/sources/resume_selected", Sources.SourceController, :resume_selected
    post "/sources/assign_profile_selected", Sources.SourceController, :assign_profile_selected
    post "/sources/delete_selected", Sources.SourceController, :delete_selected
    post "/sources/cutoff/preview", Sources.BulkCutoffController, :preview
    post "/sources/cutoff/apply", Sources.BulkCutoffController, :apply
    post "/sources/cutoff/apply_now", Sources.BulkCutoffController, :apply_now

    resources "/sources", Sources.SourceController do
      post "/archive", Sources.SourceController, :archive_channel
      post "/activate_archived", Sources.SourceController, :activate_archived_channel
      post "/restore_automatic_downloads", Sources.SourceController, :restore_automatic_downloads
      post "/automatic_downloads", Sources.SourceController, :set_automatic_downloads
      post "/start_all", Sources.SourceController, :start_all
      post "/pause_all", Sources.SourceController, :pause_all
      post "/stop_all", Sources.SourceController, :stop_all
      post "/apply_selection", Sources.SourceController, :apply_selection
      post "/force_download_pending", Sources.SourceController, :force_download_pending
      post "/force_redownload", Sources.SourceController, :force_redownload
      post "/upgrade_resolution", Sources.SourceController, :upgrade_resolution
      post "/force_index", Sources.SourceController, :force_index
      post "/force_metadata_refresh", Sources.SourceController, :force_metadata_refresh
      post "/sync_files_on_disk", Sources.SourceController, :sync_files_on_disk
      get "/relink", Sources.SourceController, :relink
      post "/relink", Sources.SourceController, :apply_relink
      post "/check_removed", Sources.SourceController, :check_removed
      post "/poster/upload", Sources.SourceController, :upload_poster
      post "/poster/url", Sources.SourceController, :set_poster_url
      post "/poster/remove", Sources.SourceController, :remove_poster

      resources "/media", MediaItems.MediaItemController, only: [:show, :edit, :update, :delete] do
        post "/force_download", MediaItems.MediaItemController, :force_download
        post "/refresh_sponsorblock", MediaItems.MediaItemController, :refresh_sponsorblock
        get "/original/files/:role", MediaItems.OriginalController, :file
        get "/original/release", MediaItems.OriginalController, :confirm
        post "/original/release", MediaItems.OriginalController, :release
        get "/original/restore", MediaItems.OriginalController, :confirm_restore
        post "/original/restore", MediaItems.OriginalController, :restore
        get "/original/promote", MediaItems.OriginalController, :confirm_promote
        post "/original/promote", MediaItems.OriginalController, :promote
        get "/original/remove", MediaItems.OriginalController, :confirm_remove
        post "/original/remove", MediaItems.OriginalController, :remove
      end
    end
  end

  # No auth or CSRF protection for the health check endpoint
  scope "/", PinchflatWeb do
    pipe_through :api

    get "/healthcheck", HealthController, :check, log: false
    get "/browser/userscripts/youtube-quick-add-source.user", BrowserUserscriptController, :youtube_quick_add
  end

  # Public so the browser can install the app before signing in; neither holds instance data.
  scope "/", PinchflatWeb do
    get "/manifest", PwaController, :manifest
    get "/service_worker", PwaController, :service_worker
  end

  # Sharing has its own scoped token authorization; the specification is public.
  scope "/api", PinchflatWeb do
    pipe_through :api

    post "/share/intake", Api.ShareController, :intake
    get "/spec", ApiSpecController, :spec
  end

  scope "/api", PinchflatWeb do
    pipe_through [:management_api, :api]

    # Media endpoints
    get "/media/recent_downloads", Api.MediaController, :recent_downloads
    get "/media", Api.MediaController, :index
    get "/media/:id", Api.MediaController, :show
    delete "/media/:id", Api.MediaController, :delete
    post "/media/:id/actions/download", Api.MediaController, :download

    # Media profile endpoints
    get "/media_profiles", Api.MediaProfileController, :index
    post "/media_profiles", Api.MediaProfileController, :create
    get "/media_profiles/:id", Api.MediaProfileController, :show
    put "/media_profiles/:id", Api.MediaProfileController, :update
    delete "/media_profiles/:id", Api.MediaProfileController, :delete

    # Search endpoint
    get "/search", Api.SearchController, :search

    get "/sources", Sources.SourceController, :index
    post "/sources", Sources.SourceController, :create

    # Source action endpoints
    post "/sources/:id/actions/download_pending", Api.SourceActionsController, :download_pending
    post "/sources/:id/actions/redownload", Api.SourceActionsController, :redownload
    post "/sources/:id/actions/index", Api.SourceActionsController, :index
    post "/sources/:id/actions/refresh_metadata", Api.SourceActionsController, :refresh_metadata
    post "/sources/:id/actions/sync_files", Api.SourceActionsController, :sync_files

    # Task endpoints
    get "/tasks", Api.TaskController, :index
    get "/tasks/:id", Api.TaskController, :show
    delete "/tasks/:id", Api.TaskController, :delete
  end

  # Statistics also accept the read-only stats token, so a dashboard needs no management credentials.
  scope "/api", PinchflatWeb do
    pipe_through [:stats_api, :api]

    get "/stats", Api.StatsController, :index
  end

  # Scalar API documentation UI
  scope "/api/docs", PinchflatWeb do
    pipe_through :browser

    get "/", ApiDocsController, :index
  end

  scope "/dev" do
    pipe_through :browser

    live_dashboard "/dashboard",
      on_mount: [PinchflatWeb.LiveAuth],
      metrics: PinchflatWeb.Telemetry,
      ecto_repos: [Pinchflat.Repo]
  end
end
