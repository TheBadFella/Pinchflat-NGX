defmodule Pinchflat.Downloading.QualityCheckWorker do
  @moduledoc """
  Checks a single freshly downloaded media item once for a better version under
  its media profile's resolution target and codec preferences.
  """

  use Oban.Worker,
    queue: :media_fetching,
    max_attempts: 3,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      keys: [:id],
      states: [:available, :scheduled, :retryable, :executing]
    ],
    tags: ["media_item", "media_fetching"]

  require Logger

  alias Pinchflat.Downloading.QualityUpgradeCheck
  alias Pinchflat.Media

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}} = job) do
    media_item = Media.get_media_item!(id)

    if Media.quality_check_due?(media_item.id) do
      case QualityUpgradeCheck.check(media_item) do
        outcome when outcome in [:queued, :unchanged, :skipped] ->
          mark_checked(media_item)
          :ok

        {:error, reason} ->
          if job.attempt >= job.max_attempts do
            Logger.warning(
              "Giving up on quality check for media item ##{media_item.id} after #{job.attempt} attempts: #{inspect(reason)}"
            )

            mark_checked(media_item)
            :ok
          else
            {:error, reason}
          end
      end
    else
      :ok
    end
  rescue
    Ecto.NoResultsError -> :ok
  end

  defp mark_checked(media_item) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    Media.update_media_item(media_item, %{quality_checked_at: now})
  end
end
