# Tailwind's Mix downloader limits the TLS certificate path depth. Use the
# builder's curl trust store to fetch the same pinned upstream executable.
version = Tailwind.configured_version()
target = Tailwind.configured_target()
path = Tailwind.bin_path()
url = "https://github.com/tailwindlabs/tailwindcss/releases/download/v#{version}/tailwindcss-#{target}"

File.mkdir_p!(Path.dirname(path))

{_, status} =
  System.cmd(
    "curl",
    ~w(--fail --silent --show-error --location --retry 5 --proto =https --proto-redir =https) ++
      ["--output", path, url]
  )

if status != 0, do: raise("Could not download Tailwind #{version} for #{target} (curl exit #{status})")

File.chmod!(path, 0o755)
{:ok, ^version} = Tailwind.bin_version()
