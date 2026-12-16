defmodule Pinchflat.SponsorBlock.RefreshWorker do
  @moduledoc false

  use Oban.Worker,
    queue: :media_fetching,
    max_attempts: 2,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable, :executing], keys: [:id]],
    tags: ["media_item", "show_in_dashboard"]

  alias Pinchflat.Media
  alias Pinchflat.Media.FileReferences
  alias Pinchflat.MediaWatch
  alias Pinchflat.MediaWatch.ReplacementIntent
  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source
  alias Pinchflat.SponsorBlock.Refresh
  alias Pinchflat.Tasks

  def kickoff(item, scheduled? \\ false) do
    job =
      if scheduled?,
        do: new(%{id: item.id, scheduled: true}, priority: 9),
        else: new(%{id: item.id})

    Repo.transaction(fn ->
      case Tasks.create_job_with_task(job, item) do
        {:ok, task} -> task
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id, args: %{"id" => id} = args}) do
    item = id |> Media.get_media_item!() |> Repo.preload(source: :media_profile)
    scheduled? = args["scheduled"] == true
    report(job_id, "Checking SponsorBlock chapters")

    with :ok <- scheduled_available(item, scheduled?),
         :ok <- available_for_edit(item),
         {:ok, item} <- record_attempt(item) do
      item
      |> refresh(scheduled?)
      |> report_result(job_id)
    end
  rescue
    Ecto.NoResultsError -> {:cancel, :media_item_missing}
  end

  defp record_attempt(item) do
    Media.update_media_item(item, %{sponsorblock_checked_at: DateTime.utc_now(:second)})
  end

  defp scheduled_available(_item, false), do: :ok

  defp scheduled_available(item, true) do
    if Application.get_env(:pinchflat, :sponsorblock_refresh_interval_days, 0) > 0 and
         item.source.enabled and is_nil(item.source.removed_at) and Refresh.configured?(item) do
      :ok
    else
      {:cancel, :scheduled_refresh_disabled}
    end
  end

  defp refresh(item, scheduled?) do
    path = item.media_filepath

    with :ok <- FileReferences.ensure_unshared_paths([path], item.id),
         :ok <- ReplacementIntent.safe_active_path(path),
         {:ok, stamp} <- ReplacementIntent.file_stamp(path),
         {:ok, output} <- Refresh.stage(item) do
      publish(item, stamp, output, scheduled?)
    end
  end

  defp report_result({:ok, :unchanged}, job_id) do
    report(job_id, "SponsorBlock chapters already up to date")
    :ok
  end

  defp report_result({:ok, :refreshed}, job_id) do
    report(job_id, "SponsorBlock chapters updated")
    :ok
  end

  defp report_result({:error, :native_chapters_unavailable}, job_id) do
    report(job_id, "Native chapters could not be verified for this file")
    {:cancel, :native_chapters_unavailable}
  end

  defp report_result({:error, :shared_download_path}, job_id) do
    report(job_id, "Another library record uses this file")
    {:cancel, :shared_download_path}
  end

  defp report_result(other, _job_id), do: other

  defp report(job_id, status) do
    if task = Tasks.get_task_by_job_id(job_id), do: Tasks.update_task_progress(task, %{progress_status: status})
  end

  defp available_for_edit(item) do
    cond do
      Pinchflat.LegacyMigration.legacy_migration_pending?() -> {:error, :migration_hold}
      item.prevent_download -> {:cancel, :media_protected}
      MediaWatch.watched?(item.id) -> {:cancel, :media_watch_protection}
      Tasks.list_tasks_for(item, "MediaDownloadWorker", [:executing]) != [] -> {:error, :download_in_progress}
      true -> :ok
    end
  end

  defp publish(item, stamp, output, scheduled?) do
    try do
      MediaWatch.with_deletion_fence(item, fn fresh ->
        fresh = Repo.preload(fresh, source: :media_profile)

        with :ok <- scheduled_available(fresh, scheduled?),
             :ok <- available_for_edit(fresh),
             true <- fresh.media_filepath == item.media_filepath and mark_config(fresh) == mark_config(item),
             :ok <- FileReferences.ensure_unshared_paths([fresh.media_filepath], fresh.id),
             :ok <- ReplacementIntent.safe_active_path(fresh.media_filepath),
             {:ok, ^stamp} <- ReplacementIntent.file_stamp(fresh.media_filepath),
             {:ok, size} <- output_size(output, stamp),
             {:ok, _} <- Media.update_media_item(fresh, %{media_size_bytes: size}),
             :ok <- publish_file(output, fresh.media_filepath) do
          {:ok, if(output == :unchanged, do: :unchanged, else: :refreshed)}
        else
          false -> {:error, :local_media_changed}
          {:ok, other} when is_map(other) -> {:error, :local_media_changed}
          {:cancel, reason} -> {:error, reason}
          {:error, reason} -> {:error, reason}
        end
      end)
    after
      if is_binary(output), do: File.rm(output)
    end
  end

  defp output_size(:unchanged, stamp), do: {:ok, stamp["size"]}

  defp output_size(path, _stamp) do
    with {:ok, %{type: :regular, size: size}} <- File.lstat(path), do: {:ok, size}
  end

  defp publish_file(:unchanged, _path), do: :ok
  defp publish_file(staged, path), do: File.rename(staged, path)

  defp mark_config(item) do
    {item.duration_seconds, item.media_id, item.source.collection_type,
     Source.effective_sponsorblock_mark_categories(item.source),
     Source.effective_sponsorblock_remove_categories(item.source)}
  end
end
