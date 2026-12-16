defmodule Pinchflat.Repo.Migrations.AddArchivedAtToSources do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :archived_at, :utc_datetime
    end
  end
end
