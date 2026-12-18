defmodule Pinchflat.SponsorBlock.RefreshDispatcherWorker do
  @moduledoc """
  Dispatches a small batch of due local chapter refreshes when scheduling is enabled.
  """

  use Oban.Worker,
    queue: :default,
    unique: [period: 60, states: [:available, :scheduled, :executing, :retryable]]

  import Ecto.Query

  alias Pinchflat.LegacyMigration
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.MediaWatch.MediaWatch, as: Watch
  alias Pinchflat.Repo
  alias Pinchflat.SponsorBlock.RefreshWorker

  @batch_size 10

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    days = Application.get_env(:pinchflat, :sponsorblock_refresh_interval_days, 0)

    if days > 0 and not LegacyMigration.legacy_migration_pending?() do
      cutoff = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(-days, :day)
      cutoff |> due_items() |> Enum.each(&RefreshWorker.kickoff(&1, true))
    end

    :ok
  end

  defp due_items(cutoff) do
    protected_watch =
      from watch in Watch,
        where: watch.media_item_id == parent_as(:item).id,
        where: is_nil(watch.released_at) or watch.archive_state != "none"

    Repo.all(
      from item in MediaItem,
        as: :item,
        join: source in assoc(item, :source),
        join: profile in assoc(source, :media_profile),
        where: source.enabled and is_nil(source.removed_at) and not like(source.collection_id, "yt-dlp:%"),
        where: not is_nil(item.media_downloaded_at) and not item.prevent_download and item.duration_seconds > 0,
        where: not is_nil(item.media_filepath),
        # Keep in step with Remux.supported_path?/1.
        where:
          like(fragment("lower(?)", item.media_filepath), "%.mp4") or
            like(fragment("lower(?)", item.media_filepath), "%.mkv") or
            like(fragment("lower(?)", item.media_filepath), "%.webm"),
        where:
          source.sponsorblock_mark_categories != ^[] or
            (is_nil(source.sponsorblock_mark_categories) and profile.sponsorblock_mark_categories != ^[]),
        where:
          source.sponsorblock_remove_categories == ^[] or
            (is_nil(source.sponsorblock_remove_categories) and
               (is_nil(profile.sponsorblock_remove_categories) or profile.sponsorblock_remove_categories == ^[])),
        where: is_nil(item.sponsorblock_checked_at) or item.sponsorblock_checked_at <= ^cutoff,
        where: not exists(subquery(protected_watch)),
        order_by: [asc_nulls_first: item.sponsorblock_checked_at, asc: item.id],
        limit: @batch_size
    )
  end
end
