defmodule Pinchflat.Repo.Migrations.AddQualityCheckFields do
  use Ecto.Migration

  def up do
    alter table(:media_profiles) do
      add :quality_check_delay_hours, :integer
    end

    alter table(:media_items) do
      add :quality_checked_at, :utc_datetime
    end

    flush()

    execute(
      "UPDATE media_items SET quality_checked_at = media_downloaded_at WHERE media_downloaded_at IS NOT NULL"
    )
  end

  def down do
    alter table(:media_items) do
      remove :quality_checked_at
    end

    alter table(:media_profiles) do
      remove :quality_check_delay_hours
    end
  end
end
