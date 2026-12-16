defmodule Pinchflat.MediaWatch.RestoreOriginalWorker do
  @moduledoc false

  use Oban.Worker,
    queue: :media_fetching,
    max_attempts: 1,
    unique: [period: :infinity, states: [:available, :scheduled, :executing], keys: [:id]],
    tags: ["media_item", "show_in_dashboard"]

  alias Pinchflat.Media
  alias Pinchflat.MediaWatch
  alias Pinchflat.Repo
  alias Pinchflat.Tasks

  def kickoff(item, token) do
    with {:ok, _watch, _digest} <- MediaWatch.check_original_restore_confirmation(item, token) do
      Repo.transaction(fn ->
        case Tasks.create_job_with_task(new(%{id: item.id, confirmation: token}), item) do
          {:ok, task} -> task
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id, args: %{"id" => id, "confirmation" => token}}) do
    task = Tasks.get_task_by_job_id(job_id)

    report = fn attrs ->
      if task, do: Tasks.update_task_progress(task, attrs)
      :ok
    end

    case MediaWatch.restore_original(Media.get_media_item!(id), token, progress: report) do
      {:ok, _item} ->
        :ok

      {:error, :original_restore_layout_changed} ->
        report.(%{progress_status: "The current file format or associated files differ from the saved original"})
        {:error, :original_restore_layout_changed}

      {:error, :shared_download_path} ->
        report.(%{progress_status: "Another library record uses a file this restore would replace"})
        {:cancel, :shared_download_path}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    Ecto.NoResultsError -> {:cancel, :media_item_missing}
  end
end
