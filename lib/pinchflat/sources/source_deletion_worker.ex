defmodule Pinchflat.Sources.SourceDeletionWorker do
  @moduledoc false

  use Oban.Worker,
    queue: :local_data,
    max_attempts: 3,
    tags: ["sources", "local_data"]

  require Logger

  alias __MODULE__
  alias Pinchflat.Sources

  @doc """
  Starts the source deletion worker. Does not attach it to a task like `kickoff_with_task/2`
  since deletion also cancels all tasks for the source

  Returns {:ok, %Task{}} | {:error, %Ecto.Changeset{}}
  """
  def kickoff(source, job_args \\ %{}, job_opts \\ []) do
    %{id: source.id}
    |> Map.merge(job_args)
    |> SourceDeletionWorker.new(job_opts)
    |> Oban.insert()
  end

  @doc """
  Deletes a source and optionally deletes its files. When the job gives up on
  its final attempt (or is discarded/cancelled), clears `marked_for_deletion_at`
  so the source reappears and can be deleted again.

  Returns {:ok, %Source{}} | :ok | {:error, term()}
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => source_id} = args} = job) do
    delete_files = Map.get(args, "delete_files", false)
    source = Sources.get_source!(source_id)

    case Sources.delete_source(source, delete_files: delete_files) do
      {:ok, _deleted_source} = ok ->
        ok

      {:error, reason} = error ->
        maybe_clear_deletion_mark(job, source_id, reason)
        error

      outcome when outcome in [:discard, :cancel] ->
        clear_deletion_mark(source_id, outcome)
        outcome

      {tag, reason} = outcome when tag in [:discard, :cancel] ->
        clear_deletion_mark(source_id, reason)
        outcome
    end
  rescue
    Ecto.NoResultsError ->
      Logger.info("#{__MODULE__} discarded: source #{source_id} not found")

    Ecto.StaleEntryError ->
      Logger.info("#{__MODULE__} discarded: source #{source_id} stale")

    exception ->
      maybe_clear_deletion_mark(job, source_id, Exception.message(exception))
      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      maybe_clear_deletion_mark(job, source_id, {kind, reason})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp maybe_clear_deletion_mark(%Oban.Job{attempt: attempt, max_attempts: max_attempts}, source_id, reason)
       when is_integer(attempt) and is_integer(max_attempts) and attempt >= max_attempts do
    clear_deletion_mark(source_id, reason, attempt, max_attempts)
  end

  defp maybe_clear_deletion_mark(_job, _source_id, _reason), do: :ok

  defp clear_deletion_mark(source_id, reason, attempt \\ nil, max_attempts \\ nil) do
    attempt_info =
      if is_integer(attempt) and is_integer(max_attempts) do
        " (attempt #{attempt}/#{max_attempts})"
      else
        ""
      end

    Logger.warning(
      "Source deletion failed for source #{source_id}#{attempt_info}; clearing deletion mark so it can be retried: #{inspect(reason)}"
    )

    Sources.clear_deletion_mark(source_id)
  end
end
