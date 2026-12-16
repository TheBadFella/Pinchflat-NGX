defmodule Pinchflat.Repo.Migrations.AddTextFilterSettingsToSources do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :text_filter_operator, :string, null: false, default: "or"
    end
  end
end
