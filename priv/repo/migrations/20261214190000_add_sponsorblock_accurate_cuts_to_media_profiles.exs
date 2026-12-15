defmodule Pinchflat.Repo.Migrations.AddSponsorblockAccurateCutsToMediaProfiles do
  use Ecto.Migration

  def change do
    alter table(:media_profiles) do
      add :sponsorblock_accurate_cuts, :boolean, default: false, null: false
    end
  end
end
