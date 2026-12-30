defmodule Pinchflat.Settings.CookieFile do
  @moduledoc """
  Manages the user-provided `cookies.txt` file that yt-dlp uses to access
  age-restricted, members-only, or otherwise gated content.

  The file lives in the configured `:extras_directory` and is created (blank)
  on boot by `Pinchflat.Boot.PreJobStartupTasks`. yt-dlp only attaches it when
  it exists and is non-empty (see `Pinchflat.YtDlp.CommandRunner`).
  """

  alias Pinchflat.Utils.FilesystemUtils, as: FSUtils

  @filename "cookies.txt"

  @doc """
  Returns the absolute path to the cookies file.
  """
  def filepath do
    base_dir = Application.get_env(:pinchflat, :extras_directory)
    Path.join(base_dir, @filename)
  end

  @doc """
  Returns true if a cookies file exists and has non-whitespace contents.
  """
  def present? do
    FSUtils.exists_and_nonempty?(filepath())
  end

  @doc """
  Reads the raw contents of the cookies file.

  Returns {:ok, binary()} | {:error, File.posix()}
  """
  def read do
    File.read(filepath())
  end

  @doc """
  Replaces the cookies file with a validated Netscape cookie jar.

  Returns :ok | {:error, :invalid_cookie_file | File.posix()}
  """
  def save_from_path(source_path) do
    with {:ok, contents} <- File.read(source_path) do
      save(contents)
    end
  end

  @doc """
  Saves a Netscape cookie jar, or clears it when explicitly allowed and blank.

  Returns :ok | {:error, :invalid_cookie_file | File.posix()}
  """
  def save(contents, opts \\ []) when is_binary(contents) do
    cond do
      not String.valid?(contents) or String.contains?(contents, <<0>>) -> {:error, :invalid_cookie_file}
      Keyword.get(opts, :allow_blank, false) and String.trim(contents) == "" -> replace("")
      valid_jar?(contents) -> replace(contents)
      true -> {:error, :invalid_cookie_file}
    end
  end

  @doc """
  Clears the cookies file by writing blank contents (rather than deleting it,
  to keep the boot-time invariant that the file exists).

  Returns :ok | {:error, File.posix()}
  """
  def clear do
    replace("")
  end

  @doc """
  Validates the cookies file _offline_ by parsing it as a Netscape-format
  cookie jar. This deliberately avoids a live network check (a public video
  succeeds even with bad cookies, while an auth-gated check fails for cookies
  only used to bypass bot-detection), so instead it surfaces the failures that
  are actually common: empty, malformed, or fully-expired files.

  Returns:
    - {:ok, %{total: n, active: n, expired: n}}
    - {:error, :empty}
    - {:error, :invalid}
  """
  def validate(now \\ System.system_time(:second)) do
    case read() do
      {:ok, contents} -> validate_contents(contents, now)
      {:error, _} -> {:error, :empty}
    end
  end

  @doc """
  Validates raw `contents` as a Netscape-format cookie jar without reading from
  disk. Returns `{:ok, %{total: n, active: n, expired: n}}` or `{:error, :empty | :invalid}`.
  """
  def validate_contents(contents, now \\ System.system_time(:second))

  def validate_contents(contents, now) when is_binary(contents) do
    if String.trim(contents) == "" do
      {:error, :empty}
    else
      cookies =
        contents
        |> String.split(["\r\n", "\n"])
        |> Enum.map(&parse_line/1)
        |> Enum.reject(&is_nil/1)

      case cookies do
        [] ->
          {:error, :invalid}

        cookies ->
          expired = Enum.count(cookies, fn expiry -> expiry != 0 and expiry < now end)

          {:ok, %{total: length(cookies), active: length(cookies) - expired, expired: expired}}
      end
    end
  end

  def validate_contents(_contents, _now), do: {:error, :invalid}

  defp replace(contents) do
    destination = filepath()
    temporary = destination <> ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    try do
      with :ok <- FSUtils.write_p(temporary, contents, [:exclusive]) do
        File.rename(temporary, destination)
      end
    after
      File.rm(temporary)
    end
  end

  defp valid_jar?(contents) do
    [header | lines] = String.split(contents, ["\r\n", "\n"])

    header in ["# Netscape HTTP Cookie File", "# HTTP Cookie File"] and
      Enum.all?(lines, &valid_jar_line?/1) and
      Enum.any?(lines, &valid_cookie_row?/1)
  end

  defp valid_jar_line?(""), do: true
  defp valid_jar_line?("#HttpOnly_" <> _ = line), do: valid_cookie_row?(line)
  defp valid_jar_line?("#" <> comment), do: not String.contains?(comment, "\r")
  defp valid_jar_line?(line), do: valid_cookie_row?(line)

  defp valid_cookie_row?(line) do
    with false <- String.contains?(line, "\r"),
         [domain, include_subdomains, "/" <> _, secure, expiry, name, value] <- String.split(line, "\t"),
         true <- include_subdomains in ["TRUE", "FALSE"] and secure in ["TRUE", "FALSE"],
         true <- Regex.match?(~r/\A(?:#HttpOnly_)?\.?[a-zA-Z0-9][a-zA-Z0-9.-]*\z/, domain),
         true <- expiry == "" or Regex.match?(~r/\A[0-9]+\z/, expiry) do
      name != "" or value != ""
    else
      _ -> false
    end
  end

  # Netscape cookie format: domain \t flag \t path \t secure \t expiry \t name \t value
  # Comment lines start with `#` (except the `#HttpOnly_` domain prefix). Returns the
  # cookie's expiry (integer) for valid lines, otherwise nil.
  defp parse_line(line) do
    cond do
      String.trim(line) == "" -> nil
      String.starts_with?(line, "#") and not String.starts_with?(line, "#HttpOnly_") -> nil
      true -> parse_fields(String.split(line, "\t"))
    end
  end

  defp parse_fields(fields) when length(fields) >= 7 do
    expiry = Enum.at(fields, 4)

    case Integer.parse(String.trim(expiry)) do
      {seconds, _} -> seconds
      :error -> nil
    end
  end

  defp parse_fields(_fields), do: nil
end
