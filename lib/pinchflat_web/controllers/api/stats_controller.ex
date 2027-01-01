defmodule PinchflatWeb.Api.StatsController do
  use PinchflatWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use Pinchflat.Media.MediaQuery

  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source
  alias Pinchflat.Profiles.MediaProfile
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias PinchflatWeb.Schemas

  tags(["Statistics"])

  operation(:index,
    operation_id: "Api.StatsController.index",
    summary: "Get statistics",
    description: "Returns application statistics",
    responses: [
      ok: {"Application statistics", "application/json", Schemas.StatsResponse}
    ]
  )

  def index(conn, _params) do
    downloaded_media_items = where(MediaQuery.new(), ^MediaQuery.downloaded())

    stats = %{
      media_profile_count: Repo.aggregate(MediaProfile, :count, :id),
      source_count: Repo.aggregate(Source, :count, :id),
      media_item_count: Repo.aggregate(downloaded_media_items, :count, :id),
      total_download_size_bytes:
        Repo.one(from(mi in downloaded_media_items, select: type(sum(mi.media_size_bytes), :integer))) || 0,
      pending_media_count: count_pending_media(),
      failed_media_count: count_media(MediaQuery.download_failed()),
      downloaded_last_24_hours_count: count_downloaded_since(1),
      downloaded_last_7_days_count: count_downloaded_since(7),
      enabled_source_count: Source |> where([s], s.enabled) |> Repo.aggregate(:count, :id),
      running_download_count: count_running_downloads()
    }

    conn
    |> put_status(:ok)
    |> json(stats)
  end

  # The same definition as the Diagnostics page's Pending Downloads.
  defp count_pending_media do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^MediaQuery.pending())
    |> Repo.aggregate(:count, :id)
  end

  defp count_media(condition) do
    MediaQuery.new()
    |> where(^condition)
    |> Repo.aggregate(:count, :id)
  end

  defp count_downloaded_since(days) do
    since = DateTime.add(DateTime.utc_now(), -days, :day)

    count_media(dynamic([mi], mi.media_downloaded_at >= ^since))
  end

  defp count_running_downloads do
    worker = inspect(MediaDownloadWorker)

    Oban.Job
    |> where([j], j.state == "executing" and j.worker == ^worker)
    |> Repo.aggregate(:count, :id)
  end
end
