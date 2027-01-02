defmodule Pinchflat.Repo.Migrations.AddMediaReplacementSkippedAtToMediaItems do
  use Ecto.Migration

  def change do
    alter table(:media_items) do
      add :media_replacement_skipped_at, :utc_datetime
    end
  end
end
