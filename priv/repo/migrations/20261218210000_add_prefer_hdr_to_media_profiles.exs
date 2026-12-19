defmodule Pinchflat.Repo.Migrations.AddPreferHdrToMediaProfiles do
  use Ecto.Migration

  def change do
    alter table(:media_profiles) do
      add :prefer_hdr, :boolean, default: false, null: false
    end
  end
end
