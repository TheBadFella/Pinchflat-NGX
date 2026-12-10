defmodule Pinchflat.Repo.Migrations.CreateLibraryVideos do
  use Ecto.Migration

  def up do
    create table(:library_videos) do
      add :provider, :string, null: false
      add :video_id, :string, null: false
    end

    create unique_index(:library_videos, [:provider, :video_id])

    create table(:library_video_acquisitions) do
      add :library_video_id, references(:library_videos, on_delete: :restrict), null: false
      add :media_item_id, references(:media_items, on_delete: :delete_all), null: false
    end

    create unique_index(:library_video_acquisitions, [:media_item_id])
    create index(:library_video_acquisitions, [:library_video_id])

    # Both adapters use the same set of ASCII characters as the application.
    id_characters =
      if repo().__adapter__() == Ecto.Adapters.Postgres do
        "item.media_id !~ '[^A-Za-z0-9_-]'"
      else
        "item.media_id NOT GLOB '*[^A-Za-z0-9_-]*'"
      end

    acquisitions = """
    FROM media_items AS item
    JOIN sources AS source ON source.id = item.source_id
    WHERE source.collection_type IN ('channel', 'playlist', 'video')
      AND source.collection_id NOT LIKE 'yt-dlp:%'
      AND length(item.media_id) = 11
      AND #{id_characters}
    """

    execute(
      "INSERT INTO library_videos (provider, video_id) SELECT DISTINCT 'youtube', item.media_id " <>
        acquisitions
    )

    execute("""
    INSERT INTO library_video_acquisitions (library_video_id, media_item_id)
    SELECT video.id, item.id
    FROM media_items AS item
    JOIN library_videos AS video ON video.provider = 'youtube' AND video.video_id = item.media_id
    JOIN sources AS source ON source.id = item.source_id
    WHERE source.collection_type IN ('channel', 'playlist', 'video')
      AND source.collection_id NOT LIKE 'yt-dlp:%'
    """)
  end

  def down do
    drop table(:library_video_acquisitions)
    drop table(:library_videos)
  end
end
