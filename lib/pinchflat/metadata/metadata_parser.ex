defmodule Pinchflat.Metadata.MetadataParser do
  @moduledoc """
  yt-dlp offers a LOT of metadata in its JSON response, some of which
  needs to be extracted and included in various models.

  For now, also squirrel all of it away in the `media_metadata` table.
  I might revisit this or pare it down later, but I'd rather need it
  and not have it, ya know?
  """

  alias Pinchflat.Downloading.FormatDetails
  alias Pinchflat.YtDlp.Media, as: YtDlpMedia

  @doc """
  Parses the given JSON response from yt-dlp and returns a map of
  the needful media_item attributes, along with anything needed for
  its associations.

  Returns map()
  """
  def parse_for_media_item(metadata) do
    Map.new()
    |> Map.merge(parse_media_metadata(metadata))
    |> Map.merge(parse_subtitle_metadata(metadata))
    |> Map.merge(parse_thumbnail_metadata(metadata))
    |> Map.merge(parse_infojson_metadata(metadata))
    |> Map.merge(FormatDetails.from_info(metadata))
  end

  defp parse_media_metadata(metadata) do
    attrs = metadata |> YtDlpMedia.response_to_struct() |> Map.from_struct()
    attrs = if is_nil(attrs.uploaded_at), do: Map.delete(attrs, :uploaded_at), else: attrs
    Map.put(attrs, :media_filepath, metadata["filepath"])
  end

  defp parse_subtitle_metadata(metadata) do
    subtitle_filepaths =
      (metadata["requested_subtitles"] || %{})
      |> Enum.flat_map(fn {lang, attrs} ->
        case subtitle_filepath(attrs) do
          nil -> []
          filepath -> [[lang, filepath]]
        end
      end)
      |> Enum.sort(fn [lang_a, _], [lang_b, _] -> lang_a < lang_b end)

    %{
      subtitle_filepaths: subtitle_filepaths
    }
  end

  defp subtitle_filepath(%{"filepath" => filepath}) when is_binary(filepath) and filepath != "", do: filepath
  defp subtitle_filepath(_attrs), do: nil

  defp parse_thumbnail_metadata(metadata) do
    thumbnail_filepath =
      (metadata["thumbnails"] || %{})
      # Reverse so that higher resolution thumbnails come first.
      # This _shouldn't_ matter yet, but I'd rather default to the best
      # in case I'm wrong.
      |> Enum.reverse()
      |> Enum.find_value(fn attrs -> attrs["filepath"] end)

    %{
      thumbnail_filepath: filepath_if_exists(thumbnail_filepath)
    }
  end

  defp parse_infojson_metadata(metadata) do
    %{
      metadata_filepath: filepath_if_exists(metadata["infojson_filename"])
    }
  end

  # NOTE: this should not be needed, but it is due to a bug in yt-dlp.
  # Can remove once this is resolved:
  # https://github.com/yt-dlp/yt-dlp/issues/9445#issuecomment-2018724344
  defp filepath_if_exists(nil), do: nil

  defp filepath_if_exists(filepath) do
    if File.exists?(filepath) do
      filepath
    else
      nil
    end
  end
end
