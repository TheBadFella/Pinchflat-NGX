defmodule Pinchflat.Repo.Migrations.AddTitleEpisodeFieldsToSources do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :episode_number_regex, :text
      add :episode_season_block_size, :integer
    end
  end
end
