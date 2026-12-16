defmodule Pinchflat.Repo.Migrations.ChangeQualityCheckDelayToMinutes do
  use Ecto.Migration

  def up do
    alter table(:media_profiles) do
      add :quality_check_delay_minutes, :integer
    end

    flush()

    execute(
      "UPDATE media_profiles SET quality_check_delay_minutes = quality_check_delay_hours * 60 WHERE quality_check_delay_hours IS NOT NULL"
    )

    drop_column(:quality_check_delay_hours)
  end

  def down do
    alter table(:media_profiles) do
      add :quality_check_delay_hours, :integer
    end

    flush()

    execute(
      "UPDATE media_profiles SET quality_check_delay_hours = CAST(CEIL(quality_check_delay_minutes / 60.0) AS INTEGER) WHERE quality_check_delay_minutes IS NOT NULL"
    )

    drop_column(:quality_check_delay_minutes)
  end

  defp drop_column(column) do
    if Pinchflat.Database.postgres?() do
      alter table(:media_profiles) do
        remove column
      end
    else
      execute("ALTER TABLE media_profiles DROP COLUMN #{column}")
    end
  end
end
