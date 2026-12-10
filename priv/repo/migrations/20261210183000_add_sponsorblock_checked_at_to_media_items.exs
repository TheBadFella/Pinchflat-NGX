defmodule Pinchflat.Repo.Migrations.AddSponsorblockCheckedAtToMediaItems do
  use Ecto.Migration

  def change do
    alter table(:media_items) do
      add :sponsorblock_checked_at, :utc_datetime
    end

    create index(:media_items, [:sponsorblock_checked_at, :id],
             where: "media_filepath IS NOT NULL AND NOT prevent_download"
           )
  end
end
