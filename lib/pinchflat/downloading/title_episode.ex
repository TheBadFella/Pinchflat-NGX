defmodule Pinchflat.Downloading.TitleEpisode do
  @moduledoc """
  Extracts episode numbers from media titles and maps them to block-based season numbers.
  """

  @default_pattern_source ~S"\bep(?:isode)?\.?\s*(?:no\.?\s*)?[-:#_]?\s*(\d{1,6})\b"
  @default_pattern Regex.compile!(@default_pattern_source, "iu")
  @default_block_size 100

  @doc """
  Returns the default regular expression pattern string used when no custom pattern is set.
  """
  def default_pattern, do: @default_pattern_source

  @doc """
  Extracts a non-negative integer episode number from `title`.

  Uses the built-in pattern when `pattern` is `nil` or blank, or compiles `pattern`
  with `"iu"` flags. Prefers a named `episode` capture group when present, then the
  first capture group, then the full match.

  Returns `{:ok, non_neg_integer()}` or `:error`.
  """
  def parse(title, pattern \\ nil)

  def parse(title, _pattern) when not is_binary(title) or title == "", do: :error

  def parse(title, pattern) when is_nil(pattern) or pattern == "" do
    extract_digits(@default_pattern, title)
  end

  def parse(title, pattern) when is_binary(pattern) do
    case Regex.compile(pattern, "iu") do
      {:ok, regex} -> extract_digits(regex, title)
      {:error, _} -> :error
    end
  end

  @doc """
  Computes the season block start for `episode` using `block_size` (default #{@default_block_size}).

  Episode 0 always maps to season 0. Positive episodes map to `div(episode - 1, block_size) * block_size`.
  """
  def season_for(episode, block_size \\ @default_block_size)
  def season_for(0, _block_size), do: 0
  def season_for(episode, nil), do: season_for(episode, @default_block_size)

  def season_for(episode, block_size)
      when is_integer(episode) and episode > 0 and is_integer(block_size) and block_size > 0 do
    div(episode - 1, block_size) * block_size
  end

  defp extract_digits(regex, title) do
    with candidate when is_binary(candidate) <- match_candidate(regex, title),
         [digits] <- Regex.run(~r/\d+/, candidate) do
      {:ok, String.to_integer(digits)}
    else
      _ -> :error
    end
  end

  defp match_candidate(regex, title) do
    case Regex.named_captures(regex, title) do
      %{"episode" => episode} when is_binary(episode) ->
        episode

      %{} ->
        case Regex.run(regex, title) do
          [_, first_group | _] -> first_group
          [whole_match] -> whole_match
          _ -> nil
        end

      nil ->
        nil
    end
  end
end
