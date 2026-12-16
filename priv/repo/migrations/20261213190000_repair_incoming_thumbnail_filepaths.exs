defmodule Pinchflat.Repo.Migrations.RepairIncomingThumbnailFilepaths do
  use Ecto.Migration

  import Ecto.Query, only: [from: 2]

  @suffix_regex ~r/\.pinchflat-incoming-[0-9a-f-]+$/

  def up do
    rows =
      repo().all(
        from(m in "media_metadata",
          where: like(m.thumbnail_filepath, "%.pinchflat-incoming-%"),
          select: {m.id, m.thumbnail_filepath}
        )
      )

    Enum.each(rows, fn {id, path} ->
      canonical = Regex.replace(@suffix_regex, path, "")

      if canonical != path do
        repo().update_all(
          from(m in "media_metadata", where: m.id == ^id),
          set: [thumbnail_filepath: canonical]
        )
      end
    end)
  end

  def down, do: :ok
end
