defmodule Pinchflat.Repo.Migrations.AddSubtitleAvailabilityToMediaItems do
  use Ecto.Migration

  def change do
    alter table(:media_items) do
      add :disable_subtitle_fetching, :boolean, default: false, null: false
      add :subtitle_availability, :string
      add :subtitle_checked_at, :utc_datetime
      add :subtitle_preferences_fingerprint, :string
    end
  end
end
