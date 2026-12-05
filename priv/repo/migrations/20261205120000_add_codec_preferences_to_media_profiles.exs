defmodule Pinchflat.Repo.Migrations.AddCodecPreferencesToMediaProfiles do
  use Ecto.Migration

  # NULL means the profile follows the global codec preferences in Settings.
  def change do
    alter table(:media_profiles) do
      add :video_codec_preference, :string
      add :audio_codec_preference, :string
    end
  end
end
