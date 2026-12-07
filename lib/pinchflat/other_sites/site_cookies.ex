defmodule Pinchflat.OtherSites.SiteCookies do
  @moduledoc """
  Manages per-site Netscape `cookies.txt` files for experimental Other Websites
  inspections and downloads under `<extras>/cookies/<site>/cookies.txt`.
  """

  require Logger

  alias Pinchflat.CookieHealth
  alias Pinchflat.Settings.CookieFile

  @filename "cookies.txt"
  @max_file_size 5_000_000
  @site_regex ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\z/

  @doc "Returns the maximum allowed cookie file size in bytes."
  def max_file_size, do: @max_file_size

  @doc "Returns the root directory where per-site cookie files are stored."
  def directory do
    Path.join(Application.fetch_env!(:pinchflat, :extras_directory), "cookies")
  end

  @doc """
  Returns the normalized site name (lowercase host without a leading `www.`)
  for an HTTP or HTTPS URL, or `nil` if the URL has no valid site.
  """
  def site_for_url(url) when is_binary(url) do
    with {:ok, %URI{scheme: scheme, host: host, userinfo: nil}} when is_binary(scheme) and is_binary(host) <-
           URI.new(String.trim(url)),
         true <- String.downcase(scheme) in ["http", "https"],
         site = host |> String.downcase() |> String.replace_prefix("www.", ""),
         true <- valid_site?(site) do
      site
    else
      _ -> nil
    end
  end

  def site_for_url(_), do: nil

  @doc "Returns whether `site` is a valid lowercase ASCII hostname."
  def valid_site?(site) when is_binary(site) do
    byte_size(site) in 1..253 and Regex.match?(@site_regex, site)
  end

  def valid_site?(_), do: false

  @doc """
  Returns `{:ok, filepath}` for `site` under `<extras>/cookies/<site>/cookies.txt`,
  or `{:error, :invalid_site}` if `site` is not a valid hostname.
  """
  def path(site) when is_binary(site) do
    normalized = String.downcase(site)

    if valid_site?(normalized) do
      root = Path.expand(directory())
      candidate = Path.expand(Path.join([root, normalized, @filename]))

      if Path.dirname(candidate) == Path.join(root, normalized) and Path.basename(candidate) == @filename and
           path_under_directory?(candidate, root) do
        {:ok, candidate}
      else
        {:error, :invalid_site}
      end
    else
      {:error, :invalid_site}
    end
  end

  def path(_), do: {:error, :invalid_site}

  @doc "Returns true when `site` has a cookie file on disk."
  def present?(site) do
    case path(site) do
      {:ok, filepath} -> File.regular?(filepath)
      {:error, :invalid_site} -> false
    end
  end

  @doc """
  Lists all sites with a saved cookie file, sorted by site name.
  Returns `[%{site: binary(), size: non_neg_integer(), updated_at: DateTime.t()}]`.
  """
  def list do
    root = directory()

    case File.ls(root) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&(&1 == String.downcase(&1) and valid_site?(&1)))
        |> Enum.flat_map(fn site ->
          with {:ok, filepath} <- path(site),
               {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} <- File.stat(filepath, time: :posix),
               {:ok, updated_at} <- DateTime.from_unix(mtime) do
            [%{site: site, size: size, updated_at: updated_at}]
          else
            _ -> []
          end
        end)
        |> Enum.sort_by(& &1.site)

      {:error, _} ->
        []
    end
  end

  @doc """
  Validates `contents` as a non-empty Netscape cookie file up to 5 MB and writes
  it for `site` with owner-only permissions where supported.

  Returns `:ok | {:error, :invalid_site | :empty | :invalid | :too_large | File.posix()}`.
  """
  def save(site, contents) when is_binary(contents) do
    with {:ok, dest} <- path(site),
         :ok <- validate_size(byte_size(contents)),
         {:ok, _summary} <- CookieFile.validate_contents(contents) do
      write_private_file(dest, contents)
    end
  end

  def save(_site, _contents), do: {:error, :invalid}

  @doc """
  Reads `source_path` (up to 5 MB), validates its Netscape cookie contents, and
  saves it for `site`.
  """
  def save_from_path(site, source_path) when is_binary(source_path) do
    with {:ok, _dest} <- path(site),
         {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(source_path),
         :ok <- validate_size(size),
         {:ok, contents} <- File.read(source_path) do
      save(site, contents)
    else
      {:error, _} = error -> error
    end
  end

  @doc """
  Deletes the cookie file for `site` and removes its site folder if empty.

  Returns `:ok | {:error, :invalid_site | File.posix()}`.
  """
  def delete(site) do
    with {:ok, filepath} <- path(site) do
      case File.rm(filepath) do
        :ok ->
          _ = File.rmdir(Path.dirname(filepath))
          :ok

        {:error, :enoent} ->
          _ = File.rmdir(Path.dirname(filepath))
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Validates the cookie file for `site` and runs `fun` with an isolated snapshot
  copy (mode 0600). Returns `{:error, reason}` if the file is missing or invalid.
  """
  def with_snapshot(site, fun) when is_function(fun, 1) do
    with {:ok, filepath} <- path(site),
         {:ok, contents} <- read_valid_cookie_file(filepath) do
      CookieHealth.with_content_snapshot(contents, fun)
    end
  end

  @doc """
  Runs `fun` with yt-dlp runner options for `site`. When `site` has a valid
  cookie file, an isolated snapshot is passed as `:cookies_filepath` with
  `use_cookies: false`. When `site` is nil or blank, `fun` runs with
  `use_cookies: false`. When `site` is given but its file is missing or invalid,
  a warning naming only the site is logged and `fun` runs with `use_cookies: false`.
  """
  def with_runner_options(site, base_opts \\ [], fun)

  def with_runner_options(site, base_opts, fun) when site in [nil, ""] and is_function(fun, 1) do
    fun.(Keyword.merge(base_opts, use_cookies: false))
  end

  def with_runner_options(site, base_opts, fun) when is_function(fun, 1) do
    case with_snapshot(site, fn snapshot_path ->
           {:snapshot_ran, fun.(Keyword.merge(base_opts, cookies_filepath: snapshot_path, use_cookies: false))}
         end) do
      {:snapshot_ran, result} ->
        result

      {:error, reason} ->
        Logger.warning("Site cookie file for #{site} is unavailable (#{reason}); running yt-dlp without cookies")
        fun.(Keyword.merge(base_opts, use_cookies: false))
    end
  end

  defp read_valid_cookie_file(filepath) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(filepath),
         :ok <- validate_size(size),
         {:ok, contents} <- File.read(filepath),
         {:ok, _summary} <- CookieFile.validate_contents(contents) do
      {:ok, contents}
    else
      {:error, :enoent} -> {:error, :not_configured}
      {:error, reason} when reason in [:empty, :invalid, :too_large] -> {:error, reason}
      {:error, reason} -> {:error, reason}
      {:ok, %File.Stat{}} -> {:error, :invalid}
    end
  end

  defp validate_size(size) when is_integer(size) and size <= @max_file_size, do: :ok
  defp validate_size(_size), do: {:error, :too_large}

  defp write_private_file(dest, contents) do
    dir = Path.dirname(dest)
    tmp = Path.join(dir, ".cookies.txt.tmp-#{Ecto.UUID.generate()}")

    try do
      with :ok <- File.mkdir_p(dir),
           :ok <- maybe_chmod(dir, 0o700),
           :ok <- File.write(tmp, contents, [:write, :binary, mode: 0o600]),
           :ok <- maybe_chmod(tmp, 0o600),
           :ok <- File.rename(tmp, dest) do
        maybe_chmod(dest, 0o600)
      end
    after
      File.rm(tmp)
    end
  end

  defp maybe_chmod(path, mode) do
    case File.chmod(path, mode) do
      :ok -> :ok
      {:error, :enotsup} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp path_under_directory?(path, root) do
    root_parts = Path.split(root)
    path_parts = Path.split(path)
    length(path_parts) > length(root_parts) and Enum.take(path_parts, length(root_parts)) == root_parts
  end
end
