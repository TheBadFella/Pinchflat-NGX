defmodule Pinchflat.OtherSites.SiteCookiesTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias Pinchflat.OtherSites.SiteCookies

  @valid_cookie ".vimeo.com\tTRUE\t/\tTRUE\t9999999999\tSESSION\tvimeo-secret-cookie\n"

  setup do
    base_dir =
      Path.join([
        System.tmp_dir!(),
        "site_cookies_test",
        Integer.to_string(:erlang.unique_integer([:positive]))
      ])

    File.mkdir_p!(base_dir)
    original = Application.get_env(:pinchflat, :extras_directory)
    Application.put_env(:pinchflat, :extras_directory, base_dir)

    on_exit(fn ->
      Application.put_env(:pinchflat, :extras_directory, original)
      File.rm_rf!(base_dir)
    end)

    {:ok, base_dir: base_dir}
  end

  describe "site_for_url/1" do
    test "extracts lowercase host without leading www." do
      assert SiteCookies.site_for_url("https://www.vimeo.com/123456") == "vimeo.com"
      assert SiteCookies.site_for_url("https://WWW.Vimeo.Com/123456") == "vimeo.com"
      assert SiteCookies.site_for_url("https://vimeo.com/123456") == "vimeo.com"
      assert SiteCookies.site_for_url("https://player.vimeo.com/video/123456") == "player.vimeo.com"
      assert SiteCookies.site_for_url("https://www.player.vimeo.com/video/123456") == "player.vimeo.com"
      assert SiteCookies.site_for_url("http://PeerTube.TV:8080/w/abc") == "peertube.tv"
      assert SiteCookies.site_for_url("  https://sub.www.example.com/watch  ") == "sub.www.example.com"
    end

    test "returns nil for invalid, non-HTTP, credentialed, or unicode URLs" do
      assert is_nil(SiteCookies.site_for_url(nil))
      assert is_nil(SiteCookies.site_for_url(""))
      assert is_nil(SiteCookies.site_for_url("not a url"))
      assert is_nil(SiteCookies.site_for_url("file:///etc/passwd"))
      assert is_nil(SiteCookies.site_for_url("ftp://vimeo.com/123"))
      assert is_nil(SiteCookies.site_for_url("https://user:pass@vimeo.com/123"))
      assert is_nil(SiteCookies.site_for_url("https://café.com/video"))
      assert is_nil(SiteCookies.site_for_url("https://www./video"))
    end
  end

  describe "path/1" do
    test "places site cookies under <extras>/cookies/<site>/cookies.txt", %{base_dir: base_dir} do
      assert {:ok, path} = SiteCookies.path("vimeo.com")
      assert path == Path.join([base_dir, "cookies", "vimeo.com", "cookies.txt"])

      assert {:ok, sub_path} = SiteCookies.path("player.vimeo.com")
      assert sub_path == Path.join([base_dir, "cookies", "player.vimeo.com", "cookies.txt"])
    end

    test "cannot escape the cookies directory" do
      for bad_site <- [
            "",
            ".",
            "..",
            "../etc",
            "../../cookies.txt",
            "foo/../bar",
            "foo/bar",
            "foo\\bar",
            "vimeo.com/extra",
            "café.com",
            "ümlaut.example",
            "bad host.com",
            "-bad.com",
            "bad-.com",
            "a..b",
            "vimeo.com\0extra",
            nil
          ] do
        assert {:error, :invalid_site} = SiteCookies.path(bad_site),
               "expected #{inspect(bad_site)} to be rejected"
      end
    end
  end

  describe "save/2, list/0, and delete/1" do
    test "saves valid Netscape cookies with owner-only permissions and lists metadata only", %{base_dir: base_dir} do
      assert :ok = SiteCookies.save("vimeo.com", @valid_cookie)
      {:ok, path} = SiteCookies.path("vimeo.com")
      assert File.read!(path) == @valid_cookie

      {:ok, file_stat} = File.stat(path)
      assert (file_stat.mode &&& 0o777) == 0o600
      {:ok, dir_stat} = File.stat(Path.dirname(path))
      assert (dir_stat.mode &&& 0o777) == 0o700

      assert [entry] = SiteCookies.list()
      assert entry.site == "vimeo.com"
      assert entry.size == byte_size(@valid_cookie)
      assert %DateTime{} = entry.updated_at
      refute Map.has_key?(entry, :contents)
      refute inspect(entry) =~ "vimeo-secret-cookie"

      assert Path.dirname(path) == Path.join([base_dir, "cookies", "vimeo.com"])
    end

    test "rejects empty, non-Netscape, and oversize payloads" do
      assert {:error, :empty} = SiteCookies.save("vimeo.com", "")
      assert {:error, :empty} = SiteCookies.save("vimeo.com", "   \n\t  ")
      assert {:error, :invalid} = SiteCookies.save("vimeo.com", "not a cookie jar\njust text")

      oversize = @valid_cookie <> String.duplicate("a", SiteCookies.max_file_size())
      assert {:error, :too_large} = SiteCookies.save("vimeo.com", oversize)
      refute SiteCookies.present?("vimeo.com")
      assert SiteCookies.list() == []
    end

    test "counts hand-placed files in list/0 and delete/1 removes file and empty site folder", %{base_dir: base_dir} do
      manual_dir = Path.join([base_dir, "cookies", "peertube.tv"])
      File.mkdir_p!(manual_dir)
      manual_file = Path.join(manual_dir, "cookies.txt")
      File.write!(manual_file, "hand-placed invalid contents")

      assert SiteCookies.present?("peertube.tv")
      assert [%{site: "peertube.tv", size: 28}] = SiteCookies.list()

      assert :ok = SiteCookies.delete("peertube.tv")
      refute File.exists?(manual_file)
      refute File.exists?(manual_dir)
      assert SiteCookies.list() == []
    end

    test "delete/1 keeps the site folder when other files exist in it", %{base_dir: base_dir} do
      assert :ok = SiteCookies.save("vimeo.com", @valid_cookie)
      site_dir = Path.join([base_dir, "cookies", "vimeo.com"])
      extra_file = Path.join(site_dir, "notes.txt")
      File.write!(extra_file, "keep")

      assert :ok = SiteCookies.delete("vimeo.com")
      refute SiteCookies.present?("vimeo.com")
      assert File.dir?(site_dir)
      assert File.exists?(extra_file)
    end
  end

  describe "with_snapshot/2" do
    test "creates an isolated 0600 snapshot and cleans it up afterward" do
      assert :ok = SiteCookies.save("vimeo.com", @valid_cookie)
      {:ok, stored_path} = SiteCookies.path("vimeo.com")

      snapshot_path =
        SiteCookies.with_snapshot("vimeo.com", fn tmp_path ->
          refute tmp_path == stored_path
          assert File.read!(tmp_path) == @valid_cookie
          {:ok, stat} = File.stat(tmp_path)
          assert (stat.mode &&& 0o777) == 0o600
          File.write!(tmp_path, "rewritten by yt-dlp")
          tmp_path
        end)

      refute File.exists?(snapshot_path)
      assert File.read!(stored_path) == @valid_cookie
    end

    test "validates hand-placed files before creating a snapshot" do
      {:ok, path} = SiteCookies.path("vimeo.com")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "not valid netscape format")

      assert {:error, :invalid} = SiteCookies.with_snapshot("vimeo.com", fn _ -> :should_not_run end)
    end
  end
end
