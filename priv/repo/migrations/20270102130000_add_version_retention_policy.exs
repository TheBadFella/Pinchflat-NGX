defmodule Pinchflat.Repo.Migrations.AddVersionRetentionPolicy do
  use Ecto.Migration

  @policies "'preserve_original', 'keep_best', 'keep_protected'"
  @kinds "'original', 'previous', 'protected', 'temporary'"

  # {table, column, column definition, check expression}
  @columns [
    {"media_profiles", "version_retention", "VARCHAR(255) NOT NULL DEFAULT 'preserve_original'",
     "version_retention IN (#{@policies})"},
    {"sources", "version_retention", "VARCHAR(255)",
     "version_retention IS NULL OR version_retention IN (#{@policies})"},
    {"media_watches", "archive_kind", "VARCHAR(255) NOT NULL DEFAULT 'original'",
     "archive_kind IN (#{@kinds})"}
  ]

  def up do
    adapter = Application.get_env(:pinchflat, :database_adapter, :sqlite)

    for {table, column, definition, check} <- @columns do
      if adapter == :sqlite do
        execute("ALTER TABLE #{table} ADD COLUMN #{column} #{definition} CHECK (#{check})")
      else
        execute("ALTER TABLE #{table} ADD COLUMN #{column} #{definition}")
        execute("ALTER TABLE #{table} ADD CONSTRAINT #{table}_#{column}_check CHECK (#{check})")
      end
    end

    # Saved copies the user already chose with "Promote current version".
    execute("""
    UPDATE media_watches SET archive_kind = 'protected'
    WHERE archive_state <> 'none'
      AND id IN (SELECT media_watch_id FROM media_watch_events WHERE kind = 'original_promoted')
    """)
  end

  # Each check belongs to its own column, so SQLite can drop the column with it.
  def down do
    for {table, column, _, _} <- Enum.reverse(@columns) do
      execute("ALTER TABLE #{table} DROP COLUMN #{column}")
    end
  end
end
