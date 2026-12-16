defmodule Pinchflat.Downloading.QualityCheckDispatcherWorker do
  @moduledoc """
  Cron worker that runs every 10 minutes and dispatches one-time quality checks
  for freshly downloaded media items whose profile has
  `quality_check_delay_minutes` enabled.
  """

  use Oban.Worker,
    queue: :default,
    unique: [period: 60, states: [:available, :scheduled, :executing, :retryable]],
    tags: ["media_fetching"]

  require Logger

  alias Pinchflat.Downloading.QualityCheckWorker
  alias Pinchflat.Media

  @batch_size 50

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if Pinchflat.LegacyMigration.legacy_migration_pending?() do
      Logger.info("Legacy migration review is pending; skipping automatic quality check dispatch")
      :ok
    else
      Media.list_quality_check_due_media_items(@batch_size)
      |> Enum.each(fn media_item ->
        %{"id" => media_item.id}
        |> QualityCheckWorker.new()
        |> Oban.insert()
      end)

      :ok
    end
  end
end
