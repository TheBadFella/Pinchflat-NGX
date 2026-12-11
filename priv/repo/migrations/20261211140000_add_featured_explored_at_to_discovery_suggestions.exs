defmodule Pinchflat.Repo.Migrations.AddFeaturedExploredAtToDiscoverySuggestions do
  use Ecto.Migration

  def change do
    alter table(:channel_discovery_suggestions) do
      add :featured_explored_at, :utc_datetime
    end
  end
end
