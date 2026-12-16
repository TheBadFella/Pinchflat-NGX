defmodule Pinchflat.Repo.Migrations.AddMediaFilesRemovedToDeletionEvents do
  use Ecto.Migration

  def change do
    alter table(:deletion_events) do
      add :media_files_removed, :integer
    end
  end
end
