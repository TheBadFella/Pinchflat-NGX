defmodule Pinchflat.Repo.Migrations.SeparateIndexAndDownloadCutoffs do
  use Ecto.Migration

  # The Indexing Cutoff Date no longer limits downloads and the Download Cutoff
  # Date no longer limits indexing. Keep existing channels behaving as before.
  def up do
    postgres? = repo().__adapter__() == Ecto.Adapters.Postgres

    {published, rolling_date} =
      if postgres? do
        {"media_items.uploaded_at::date",
         "(timezone('utc', now())::date - sources.download_cutoff_days)"}
      else
        {"date(media_items.uploaded_at)",
         "date('now', '-' || sources.download_cutoff_days || ' days')"}
      end

    download_cutoff =
      "COALESCE(sources.download_cutoff_date, " <>
        "CASE WHEN sources.download_cutoff_days > 0 THEN #{rolling_date} END)"

    # Videos only the Indexing Cutoff Date was holding back must not start
    # downloading. Videos before the Download Cutoff Date stay governed by it.
    execute """
    UPDATE media_items SET prevent_download = TRUE
    WHERE media_filepath IS NULL AND prevent_download = FALSE AND EXISTS (
      SELECT 1 FROM sources
      WHERE sources.id = media_items.source_id
        AND sources.collection_type = 'channel'
        AND #{published} < sources.index_cutoff_date
        AND (#{download_cutoff} IS NULL OR #{published} >= #{download_cutoff})
    )
    """

    # A Download Cutoff Date used to stop the scan too. Without this, those
    # channels would suddenly index their whole history.
    execute """
    UPDATE sources SET index_cutoff_date = #{download_cutoff}
    WHERE collection_type = 'channel' AND index_cutoff_date IS NULL AND #{download_cutoff} IS NOT NULL
    """
  end

  def down, do: :ok
end
