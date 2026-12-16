defmodule Pinchflat.Repo.Migrations.AddDescriptionFilterToSources do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :description_filter_regex, :text
    end
  end
end
