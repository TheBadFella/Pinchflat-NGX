defmodule Pinchflat.Repo.Migrations.AddFastIndexFrequencyToSources do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :fast_index_frequency_minutes, :integer, null: false, default: 10
    end
  end
end
