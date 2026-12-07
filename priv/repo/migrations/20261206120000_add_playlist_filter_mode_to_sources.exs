defmodule Pinchflat.Repo.Migrations.AddPlaylistFilterModeToSources do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :playlist_filter_mode, :string, default: "exclude", null: false
    end
  end
end
