defmodule Pinchflat.Repo.Migrations.AddMatchDescriptionHashtagsToSources do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :match_description_hashtags, :boolean, null: false, default: false
    end
  end
end
