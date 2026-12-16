defmodule Pinchflat.Repo.Migrations.AddPlaylistExclusionsToSources do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :excluded_playlist_ids, {:array, :string}, default: [], null: false
      add :playlist_exclusions_synced, :boolean, default: true, null: false
    end
  end
end
