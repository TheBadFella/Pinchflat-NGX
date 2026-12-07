# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

database_adapter =
  case System.get_env("DATABASE_ADAPTER", "sqlite") do
    "sqlite" -> :sqlite
    "postgres" -> :postgres
    adapter -> raise "unsupported DATABASE_ADAPTER: #{inspect(adapter)} (expected sqlite or postgres)"
  end

config :pinchflat,
  ecto_repos: [Pinchflat.Repo],
  database_adapter: database_adapter,
  generators: [timestamp_type: :utc_datetime],
  env: config_env(),
  build_track: "stable",
  build_sha: nil,
  # Specifying backend data here makes mocking and local testing SUPER easy
  yt_dlp_executable: System.find_executable("yt-dlp"),
  apprise_executable: System.find_executable("apprise"),
  yt_dlp_runner: Pinchflat.YtDlp.CommandRunner,
  apprise_runner: Pinchflat.Lifecycle.Notifications.CommandRunner,
  disk_space_checker: Pinchflat.Diagnostics.DiskSpaceChecker,
  media_directory: "/downloads",
  # Optional local staging root for completed downloads. Nil preserves direct
  # writes to media_directory.
  download_staging_directory: nil,
  # The user may or may not store metadata for their needs, but the app will always store its copy
  metadata_directory: "/config/metadata",
  extras_directory: "/config/extras",
  postgres_backup_directory: nil,
  pg_dump_executable: nil,
  tmpfile_directory: Path.join([System.tmp_dir!(), "pinchflat", "data"]),
  # Setting BASIC_AUTH_USERNAME and BASIC_AUTH_PASSWORD implies you want to use basic auth.
  # If either is unset, basic auth will not be used.
  basic_auth_username: "",
  basic_auth_password: "",
  # Optional OIDC/OAuth2 single sign-on. Set at runtime from OIDC_ISSUER,
  # OIDC_CLIENT_ID, and OIDC_CLIENT_SECRET (see runtime.exs). When unset,
  # SSO is disabled and the app behaves as it did before this feature.
  oidc: nil,
  expose_feed_endpoints: false,
  file_watcher_poll_interval: 1000,
  db_maintenance_poll_interval: 15_000,
  # Maximum time reconcile apply waits for other executing Oban jobs to finish
  # while queues are paused before returning the plan to ready and resuming queues.
  reconcile_wait_timeout_ms: 1_800_000,
  # How many media items reconcile applies in parallel. Only matters for the
  # network-bound online/full backfills (thumbnails/subtitles) — local moves are
  # instant. Kept low by default (and tied to YT_DLP_WORKER_CONCURRENCY at runtime)
  # so we don't hammer YouTube and earn a rate-limit/IP ban. Overridden in runtime.exs.
  reconcile_backfill_concurrency: 2,
  channel_discovery: [
    max_sources: 100,
    max_candidates: 100,
    max_related_seeds: 10,
    max_validated: 50,
    sample_pool_size: 50,
    sample_size: 12,
    max_metadata_bytes: 512 * 1024,
    max_text_bytes: 1 * 1024 * 1024,
    max_entries: 25,
    max_output_bytes: 256 * 1024,
    validation_concurrency: 4,
    validation_timeout: 15_000,
    featured_timeout: 15_000,
    validation_refresh_after_seconds: 86_400
  ],
  timezone: "UTC",
  base_route_path: "/"

if database_adapter == :sqlite do
  config :pinchflat, Pinchflat.Repo,
    journal_mode: :wal,
    synchronous: :normal,
    default_transaction_mode: :immediate,
    cache_size: -64_000,
    temp_store: :memory,
    busy_timeout: 30_000,
    timeout: 45_000,
    pool_size: 10
end

# Configures the endpoint
config :pinchflat, PinchflatWeb.Endpoint,
  url: [host: "localhost", port: 8945],
  # NOTE: this must be updated if ever deployed traditionally (ie: not self-hosted)
  check_origin: false,
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: PinchflatWeb.ErrorHTML, json: PinchflatWeb.ErrorJSON],
    # Error pages use a dedicated standalone layout (no `layout:` — inner layout
    # stays disabled). The app/root layouts need assigns (flash) and database
    # access that the error-rendering conn doesn't have.
    root_layout: {PinchflatWeb.Layouts, :error}
  ],
  pubsub_server: Pinchflat.PubSub,
  live_view: [signing_salt: "/t5878kO"]

oban_database_options =
  case database_adapter do
    :sqlite -> [engine: Oban.Engines.Lite, notifier: Oban.Notifiers.PG]
    :postgres -> [engine: Oban.Engines.Basic, notifier: Oban.Notifiers.Postgres]
  end

config :pinchflat, Oban, Keyword.merge([repo: Pinchflat.Repo], oban_database_options)

# Configures the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :pinchflat, Pinchflat.Mailer, adapter: Swoosh.Adapters.Local

# Configure esbuild (the version is required)
config :esbuild,
  # renovate: datasource=npm depName=esbuild
  version: "0.28.2",
  default: [
    args:
      ~w(js/app.js --bundle --target=es2017 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  # renovate: datasource=github-releases depName=tailwindlabs/tailwindcss extractVersion=^v(?<version>.+)$
  version: "4.3.5",
  default: [
    args: ~w(
      --input=css/app.css
      --output=../priv/static/assets/app.css
    ),
    cd: Path.expand("../assets", __DIR__)
  ]

# Configures Elixir's Logger. Timestamps are rendered in the app's configured
# timezone by Pinchflat.LoggerFormatter (utc_log: true so it receives UTC and
# converts) rather than the BEAM's OS-derived local time, which didn't honour TZ.
config :logger, :default_formatter,
  format: {Pinchflat.LoggerFormatter, :format},
  metadata: [:request_id],
  utc_log: true

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

config :phoenix, :filter_parameters, [
  "password",
  "secret",
  "token",
  "apprise_server",
  "youtube_api_key",
  "jellyfin_api_key",
  "emby_api_key"
]

config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase

config :pinchflat, Pinchflat.PromEx,
  disabled: true,
  manual_metrics_start_delay: :no_delay,
  drop_metrics_groups: [],
  metrics_server: :disabled

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
