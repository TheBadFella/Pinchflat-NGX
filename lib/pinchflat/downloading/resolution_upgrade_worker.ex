defmodule Pinchflat.Downloading.ResolutionUpgradeWorker do
  @moduledoc """
  Re-downloads a source's videos whose downloaded resolution is below what its
  media profile prefers, but only when YouTube now offers a resolution closer
  to the preference. Each candidate's formats are checked again with yt-dlp, so
  videos that finished processing higher resolutions after download are found.
  At the same resolution, a better configured codec can also qualify.

  Videos downloaded before format details were recorded use the info JSON
  stored with them. Videos with neither are skipped.
  """

  use Pinchflat.Media.MediaQuery

  use Oban.Worker,
    queue: :media_fetching,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable, :executing]],
    tags: ["sources", "media_fetching", "show_in_dashboard"]

  require Logger

  alias __MODULE__
  alias Pinchflat.Downloading.QualityUpgradeCheck
  alias Pinchflat.Repo
  alias Pinchflat.Sources
  alias Pinchflat.Tasks

  @doc """
  Queues a resolution upgrade check for a source.

  Returns {:ok, %Task{}} | {:error, :duplicate_job} | {:error, %Ecto.Changeset{}}
  """
  def kickoff_with_task(source, opts \\ []) do
    %{id: source.id}
    |> ResolutionUpgradeWorker.new(opts)
    |> Tasks.create_job_with_task(source)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => source_id}}) do
    source = source_id |> Sources.get_source!() |> Repo.preload(:media_profile)

    case QualityUpgradeCheck.target_height(source.media_profile) do
      nil ->
        Logger.info("Source ##{source.id} downloads audio only; no resolution upgrade to check")

      target ->
        queued =
          MediaQuery.new()
          |> where(^MediaQuery.for_source(source))
          |> where(^MediaQuery.downloaded())
          |> Repo.all()
          |> Enum.count(&(QualityUpgradeCheck.check(&1) == :queued))

        Logger.info("Queued #{queued} quality upgrades for source ##{source.id} (target #{target}p)")
    end

    :ok
  rescue
    Ecto.NoResultsError -> :ok
  end
end
