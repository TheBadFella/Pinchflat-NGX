defmodule Pinchflat.Repo.Migrations.AddCookieSiteToSources do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :cookie_site, :string
    end
  end
end
