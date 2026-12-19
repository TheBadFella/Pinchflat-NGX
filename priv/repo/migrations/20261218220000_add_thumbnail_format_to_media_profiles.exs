defmodule Pinchflat.Repo.Migrations.AddThumbnailFormatToMediaProfiles do
  use Ecto.Migration

  def change do
    alter table(:media_profiles) do
      add :thumbnail_format, :string, default: "jpg", null: false
    end
  end
end
