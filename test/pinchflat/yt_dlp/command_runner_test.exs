defmodule Pinchflat.YtDlp.CommandRunnerTest do
  use Pinchflat.DataCase

  import ExUnit.CaptureLog
  import Pinchflat.PluginFixtures

  alias Pinchflat.Settings
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.YtDlp.PluginDiagnostics
  alias Pinchflat.YtDlp.PluginDirectory

  alias Pinchflat.YtDlp.CommandRunner, as: Runner

  @original_executable Application.compile_env(:pinchflat, :yt_dlp_executable)
  @media_url "https://www.youtube.com/watch?v=-LHXuyzpex0"

  setup do
    on_exit(&reset_executable/0)
  end

  describe "run/4" do
    test "returns the output and status when the command succeeds" do
      assert {:ok, _output} = Runner.run(@media_url, :foo, [], "")
    end

    test "considers a 101 exit code as being successful" do
      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/101_exit_code.sh", fn ->
        assert {:ok, _output} = Runner.run(@media_url, :foo, [], "")
      end)
    end

    test "passes the media URL after the end of options" do
      assert {:ok, output} = Runner.run(@media_url, :foo, [:ignore_errors], "")

      assert String.starts_with?(output, "--ignore-errors ")
      assert String.ends_with?(String.trim_trailing(output), " -- #{@media_url}")
    end

    test "automatically includes the --print-to-file flag" do
      assert {:ok, output} = Runner.run(@media_url, :foo, [], "%(id)s")

      assert String.contains?(output, "--print-to-file %(id)s /tmp/")
    end

    test "returns the output and status when the command fails" do
      wrap_executable("/bin/false", fn ->
        assert {:error, "", 1} = Runner.run(@media_url, :foo, [], "")
      end)
    end

    test "optionally lets you specify an output_filepath" do
      assert {:ok, output} = Runner.run(@media_url, :foo, [], "%(id)s", output_filepath: "/tmp/yt-dlp-output.json")

      assert String.contains?(output, "--print-to-file %(id)s /tmp/yt-dlp-output.json")
    end
  end

  describe "run/4 when yt-dlp filters out the media" do
    test "returns a skip for a video rejected by --datebefore" do
      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/filter_skip.sh", fn ->
        assert {:skipped, message} = Runner.run(@media_url, :download, [:no_simulate], "after_move:%()j")
        assert message =~ "upload date is not in range"
      end)
    end

    test "returns a skip for a video rejected by --match-filter" do
      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/match_filter_skip.sh", fn ->
        assert {:skipped, message} = Runner.run(@media_url, :download, [:no_simulate], "after_move:%()j")
        assert message =~ "does not pass filter"
      end)
    end

    test "returns the output for a video that passes the filters" do
      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/successful_download.sh", fn ->
        assert {:ok, output} = Runner.run(@media_url, :download, [:no_simulate], "after_move:%()j")
        assert output =~ "Old video"
      end)
    end

    test "keeps an empty output as an error when the media failed after filtering" do
      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/post_filter_failure.sh", fn ->
        assert {:ok, ""} = Runner.run(@media_url, :download, [:no_simulate], "after_move:%()j")
      end)
    end

    test "keeps an empty output as an error when no filter stage ran" do
      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/empty_output.sh", fn ->
        assert {:ok, ""} = Runner.run(@media_url, :download, [:no_simulate], "after_move:%()j")
      end)
    end

    test "keeps a missing output file as an I/O error" do
      output_filepath = Path.join(System.tmp_dir!(), "missing-yt-dlp-output-#{System.unique_integer([:positive])}.json")
      File.rm(output_filepath)

      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/empty_output.sh", fn ->
        assert {:error, :enoent} =
                 Runner.run(@media_url, :download, [:no_simulate], "after_move:%()j", output_filepath: output_filepath)
      end)
    end

    test "does not treat a 101 exit as a filter skip" do
      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/101_exit_code.sh", fn ->
        assert {:ok, ""} = Runner.run(@media_url, :download, [:no_simulate], "after_move:%()j")
      end)
    end
  end

  describe "run/4 when testing external file options" do
    setup do
      base_dir = Application.get_env(:pinchflat, :extras_directory)
      cookie_file = Path.join(base_dir, "cookies.txt")
      yt_dlp_file = Path.join([base_dir, "yt-dlp-configs", "main.txt"])

      {:ok, cookie_file: cookie_file, yt_dlp_file: yt_dlp_file}
    end

    test "includes cookie options when cookies.txt exists and enabled", %{cookie_file: cookie_file} do
      FilesystemUtils.write_p!(cookie_file, "cookie data")

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "", use_cookies: true)

      assert [_, snapshot] = Regex.run(~r/--cookies (\S+)/, output)
      refute snapshot == cookie_file
      refute File.exists?(snapshot)
      assert File.read!(cookie_file) == "cookie data"
    end

    test "cookie writeback cannot alter the shared file, including failed and streaming runs", %{
      cookie_file: cookie_file
    } do
      FilesystemUtils.write_p!(cookie_file, "original cookies")

      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/cookie_writeback.py", fn ->
        for action <- [:get_media_attributes, :index, :download], failure? <- [false, true] do
          url = if failure?, do: @media_url <> "&cookie_failure", else: @media_url
          opts = [use_cookies: true] ++ if action == :download, do: [progress_handler: fn _ -> :ok end], else: []
          result = Runner.run(url, action, [], "%()j", opts)

          output =
            if failure? do
              assert {:error, output, 1} = result
              output
            else
              assert {:ok, output} = result
              output
            end

          data = Jason.decode!(output)
          assert data["cookie_contents"] == "original cookies"
          assert data["cookie_mode"] == 0o600
          refute data["cookie_path"] == cookie_file
          refute File.exists?(data["cookie_path"])
          assert File.read!(cookie_file) == "original cookies"
        end
      end)
    end

    test "concurrent cookie runs get separate snapshots", %{cookie_file: cookie_file} do
      FilesystemUtils.write_p!(cookie_file, "original cookies")

      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/cookie_writeback.py", fn ->
        results =
          1..4
          |> Enum.map(fn _ -> Task.async(fn -> Runner.run(@media_url, :index, [], "%()j", use_cookies: true) end) end)
          |> Enum.map(&Task.await/1)

        paths =
          Enum.map(results, fn {:ok, output} ->
            data = Jason.decode!(output)
            assert data["cookie_contents"] == "original cookies"
            refute File.exists?(data["cookie_path"])
            data["cookie_path"]
          end)

        assert length(Enum.uniq(paths)) == 4
        assert File.read!(cookie_file) == "original cookies"
      end)
    end

    test "uses the health check's caller-owned snapshot", %{cookie_file: cookie_file} do
      FilesystemUtils.write_p!(cookie_file, "original cookies")

      Pinchflat.CookieHealth.with_cookie_snapshot(fn path ->
        assert {:ok, output} = Runner.run(@media_url, :foo, [], "", cookies_filepath: path)
        assert output =~ "--cookies #{path}"
        assert File.exists?(path)
      end)
    end

    test "doesn't include cookie options when cookies.txt exists but disabled", %{cookie_file: cookie_file} do
      FilesystemUtils.write_p!(cookie_file, "cookie data")

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "", use_cookies: false)

      refute String.contains?(output, "--cookies #{cookie_file}")
    end

    test "doesn't include cookie options when cookies.txt blank", %{cookie_file: cookie_file} do
      FilesystemUtils.write_p!(cookie_file, " \n \n ")

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "", use_cookies: true)

      refute String.contains?(output, "--cookies")
      refute String.contains?(output, cookie_file)
    end

    test "doesn't include cookie options when cookies.txt doesn't exist", %{cookie_file: cookie_file} do
      File.rm(cookie_file)

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "", use_cookies: true)

      refute String.contains?(output, "--cookies")
      refute String.contains?(output, cookie_file)

      # Cleanup
      FilesystemUtils.write_p!(cookie_file, "")
    end
  end

  describe "run/4 when testing rate limit options" do
    test "includes sleep interval options by default" do
      Settings.set(extractor_sleep_interval_seconds: 5)

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--sleep-interval")
      assert String.contains?(output, "--sleep-requests")
      assert String.contains?(output, "--sleep-subtitles")
    end

    test "doesn't include sleep interval options when skip_sleep_interval is true" do
      assert {:ok, output} = Runner.run(@media_url, :foo, [], "", skip_sleep_interval: true)

      refute String.contains?(output, "--sleep-interval")
      refute String.contains?(output, "--sleep-requests")
      refute String.contains?(output, "--sleep-subtitles")
    end

    test "doesn't include sleep interval options when extractor_sleep_interval_seconds is 0" do
      Settings.set(extractor_sleep_interval_seconds: 0)

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      refute String.contains?(output, "--sleep-interval")
      refute String.contains?(output, "--sleep-requests")
      refute String.contains?(output, "--sleep-subtitles")
    end

    test "includes limit_rate option when specified" do
      Settings.set(download_throughput_limit: "100K")

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--limit-rate 100K")
    end

    test "doesn't include limit_rate option when download_throughput_limit is nil" do
      Settings.set(download_throughput_limit: nil)

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      refute String.contains?(output, "--limit-rate")
    end
  end

  describe "run/4 when testing global options" do
    test "creates windows-safe filenames" do
      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--windows-filenames")
    end

    test "runs quietly" do
      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--quiet")
    end

    test "sets the cache directory" do
      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--cache-dir /tmp/test/tmpfiles/yt-dlp-cache")
    end

    test "selects the packaged QuickJS runtime explicitly" do
      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--no-js-runtimes")
      assert String.contains?(output, "--js-runtimes quickjs:/usr/local/bin/qjs")
    end

    test "uses a configured QuickJS executable path" do
      previous = Application.get_env(:pinchflat, :qjs_executable)
      Application.put_env(:pinchflat, :qjs_executable, "/opt/custom/qjs")
      on_exit(fn -> restore_env(:qjs_executable, previous) end)

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--js-runtimes quickjs:/opt/custom/qjs")
    end
  end

  describe "run/4 when testing plugin options" do
    setup do
      File.rm_rf(PluginDirectory.path())
      File.rm_rf(PluginDirectory.config_directory())

      on_exit(fn ->
        File.rm_rf(PluginDirectory.path())
        File.rm_rf(PluginDirectory.config_directory())
      end)

      :ok
    end

    test "does not add plugin directories when none are installed" do
      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      refute String.contains?(output, "--plugin-dirs")
    end

    test "does not add plugin directories when only hidden files exist" do
      File.mkdir_p!(PluginDirectory.path())
      File.write!(Path.join(PluginDirectory.path(), ".keep"), "")

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      refute String.contains?(output, "--plugin-dirs")
    end

    test "adds the managed plugin directory when a folder package exists" do
      File.mkdir_p!(Path.join([PluginDirectory.path(), "sample", "yt_dlp_plugins"]))

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--plugin-dirs #{PluginDirectory.path()}")
    end

    test "adds the managed plugin directory when an archive exists" do
      File.mkdir_p!(PluginDirectory.path())
      File.write!(Path.join(PluginDirectory.path(), "sample.zip"), "zipdata")

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--plugin-dirs #{PluginDirectory.path()}")
    end

    test "keeps POT extractor options alongside the managed plugin directory" do
      original_url = Application.get_env(:pinchflat, :po_token_provider_url)
      Application.put_env(:pinchflat, :po_token_provider_url, "http://pot-provider:4416")
      on_exit(fn -> Application.put_env(:pinchflat, :po_token_provider_url, original_url) end)

      File.mkdir_p!(Path.join([PluginDirectory.path(), "sample", "yt_dlp_plugins"]))

      assert {:ok, output} = Runner.run(@media_url, :foo, Pinchflat.YtDlp.PoTokenProvider.options(), "")

      assert String.contains?(output, "--plugin-dirs #{PluginDirectory.path()}")
      assert String.contains?(output, "--extractor-args youtubepot-bgutilhttp:base_url=http://pot-provider:4416")
    end

    test "adds plugin config locations" do
      source = plugin_zip_file_fixture()
      on_exit(fn -> File.rm(source) end)

      assert {:ok, _entry} = PluginDirectory.install_archive(source, filename: "sample.zip")
      assert :ok = PluginDirectory.save_config("sample.zip", "--force-ipv4\n")
      assert {:ok, config_path} = PluginDirectory.config_path("sample.zip")

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--config-locations #{config_path}")
    end

    test "does not add plugin config locations when no config exists" do
      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      refute String.contains?(output, "--config-locations")
    end

    test "keeps the packaged QuickJS selection after plugin config locations" do
      source = plugin_zip_file_fixture()
      on_exit(fn -> File.rm(source) end)

      assert {:ok, _entry} = PluginDirectory.install_archive(source, filename: "sample.zip")
      assert :ok = PluginDirectory.save_config("sample.zip", "--js-runtimes deno\n")

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      args = String.split(output)
      config_index = Enum.find_index(args, &(&1 == "--config-locations"))
      runtime_index = Enum.find_index(args, &(&1 == "--js-runtimes"))

      assert is_integer(config_index)
      assert is_integer(runtime_index)
      assert config_index < runtime_index
    end
  end

  describe "run/4 when testing plugin diagnostics" do
    test "logs plugin import errors even when the command succeeds" do
      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/plugin_import_error.sh", fn ->
        log =
          with_debug_logs(fn ->
            capture_log(fn ->
              assert {:ok, _output} = Runner.run(@media_url, :foo, [], "")
            end)
          end)

        assert log =~ "[yt-dlp plugins]"
        assert log =~ "yt_dlp_plugins.postprocessor.sample"
      end)
    end

    test "completes the command when the plugin failure alert is delivered" do
      PluginDiagnostics.reset_alert_state()
      on_exit(&PluginDiagnostics.reset_alert_state/0)
      Settings.set(apprise_server: "json://localhost")
      expect(AppriseRunnerMock, :run, 1, fn ["json://localhost"], _opts -> {:ok, ""} end)

      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/plugin_import_error.sh", fn ->
        log =
          with_debug_logs(fn ->
            capture_log(fn ->
              assert {:ok, _output} = Runner.run(@media_url, :foo, [], "")
            end)
          end)

        assert log =~ "Sent plugin failure alert"
        refute log =~ "Plugin diagnostics failed"
      end)
    end
  end

  describe "run/4 when testing misc options" do
    test "includes --restrict-filenames when enabled" do
      Settings.set(restrict_filenames: true)

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      assert String.contains?(output, "--restrict-filenames")
    end

    test "doesn't include --restrict-filenames when disabled" do
      Settings.set(restrict_filenames: false)

      assert {:ok, output} = Runner.run(@media_url, :foo, [], "")

      refute String.contains?(output, "--restrict-filenames")
    end
  end

  describe "version/0" do
    test "adds the version arg" do
      assert {:ok, output} = Runner.version()

      assert String.contains?(output, "--version")
    end
  end

  describe "update/1" do
    setup do
      executable = Path.join(System.tmp_dir!(), "yt-dlp-update-test-#{System.unique_integer([:positive])}")
      File.cp!(@original_executable, executable)
      File.chmod!(executable, 0o755)
      Application.put_env(:pinchflat, :yt_dlp_executable, executable)
      on_exit(fn -> File.rm(executable) end)
      {:ok, executable: executable}
    end

    test "adds the update arg for the stable target" do
      assert {:ok, output} = Runner.update("stable")

      assert String.contains?(output, "--update")
    end

    test "targets the nightly channel" do
      assert {:ok, output} = Runner.update("nightly")

      assert String.contains?(output, "--update-to nightly")
    end

    test "pins to an exact version" do
      assert {:ok, output} = Runner.update("2025.12.08")

      assert String.contains?(output, "--update-to yt-dlp/yt-dlp@2025.12.08")
    end

    test "pins to an exact nightly build via the nightly channel alias" do
      assert {:ok, output} = Runner.update("nightly@2025.12.08.123456")

      assert String.contains?(output, "--update-to nightly@2025.12.08.123456")
    end

    test "treats a 100 exit code (yt-dlp's update error code) as a failure" do
      wrap_executable("/app/test/support/scripts/yt-dlp-mocks/100_exit_code.sh", fn ->
        assert {:error, _output} = Runner.update("nightly")
      end)
    end

    test "keeps the current executable when an update modifies its copy then fails", %{executable: executable} do
      script = "#!/bin/sh\necho changed >> \"$0\"\nexit 100\n"
      File.write!(executable, script)

      assert {:error, _} = Runner.update("stable")
      assert File.read!(executable) == script
    end

    test "replaces the executable when the candidate accepts the QuickJS runtime", %{executable: executable} do
      source = fixture("nightly_candidate.sh")
      File.cp!(source, executable)
      File.chmod!(executable, 0o755)

      log =
        with_debug_logs(fn ->
          capture_log(fn ->
            assert {:ok, _output} = Runner.update("stable")
          end)
        end)

      refute log =~ "[error]"
      assert log =~ "[debug]"
      assert log =~ "exited: 2"
      assert File.read!(executable) == File.read!(source)
      assert Path.wildcard(executable <> ".*") == []
    end

    test "keeps the current executable when the candidate rejects the QuickJS runtime", %{executable: executable} do
      source = fixture("incompatible_js_runtime.sh")
      File.cp!(source, executable)
      File.chmod!(executable, 0o755)

      log =
        with_debug_logs(fn ->
          capture_log(fn ->
            assert {:error, message} = Runner.update("stable")
            assert message =~ "Refusing to replace yt-dlp"
            assert message =~ "no such option"
          end)
        end)

      assert log =~ "no such option"
      assert File.read!(executable) == File.read!(source)
      assert Path.wildcard(executable <> ".*") == []
    end

    test "refuses the update when the configured JavaScript runtime cannot run", %{executable: executable} do
      previous = Application.get_env(:pinchflat, :qjs_executable)
      missing = Path.join(System.tmp_dir!(), "missing-qjs-#{System.unique_integer([:positive])}")
      Application.put_env(:pinchflat, :qjs_executable, missing)
      on_exit(fn -> restore_env(:qjs_executable, previous) end)

      original = File.read!(executable)

      assert {:error, message} = Runner.update("stable")

      assert message =~ "Refusing to replace yt-dlp"
      assert message =~ "could not run"
      assert File.read!(executable) == original
      assert Path.wildcard(executable <> ".*") == []
    end

    test "downloads a transient nightly failure into a sibling candidate", %{executable: executable} do
      File.cp!(fixture("transient_update_failure.sh"), executable)
      File.chmod!(executable, 0o755)
      File.chmod!(fixture("fake_curl.sh"), 0o755)

      log = Path.join(System.tmp_dir!(), "fake-curl-#{System.unique_integer([:positive])}.log")
      previous_curl = Application.get_env(:pinchflat, :curl_executable)
      Application.put_env(:pinchflat, :curl_executable, fixture("fake_curl.sh"))
      System.put_env("FAKE_CURL_SOURCE", fixture("nightly_candidate.sh"))
      System.put_env("FAKE_CURL_LOG", log)

      on_exit(fn ->
        restore_env(:curl_executable, previous_curl)
        System.delete_env("FAKE_CURL_SOURCE")
        System.delete_env("FAKE_CURL_LOG")
        File.rm(log)
      end)

      assert {:ok, _output} = Runner.update("nightly")
      assert File.read!(executable) =~ "downloaded nightly candidate"

      downloaded_path = log |> File.read!() |> String.trim()
      assert Path.dirname(downloaded_path) == Path.dirname(executable)
      refute File.exists?(Path.join(System.tmp_dir!(), "yt-dlp-nightly-download"))
      assert Path.wildcard(executable <> ".*") == []
    end
  end

  defp with_debug_logs(fun) do
    previous_level = Logger.level()
    Logger.configure(level: :debug)

    try do
      fun.()
    after
      Logger.configure(level: previous_level)
    end
  end

  defp wrap_executable(new_executable, fun) do
    Application.put_env(:pinchflat, :yt_dlp_executable, new_executable)
    fun.()
    reset_executable()
  end

  def reset_executable do
    Application.put_env(:pinchflat, :yt_dlp_executable, @original_executable)
  end

  defp restore_env(key, nil), do: Application.delete_env(:pinchflat, key)
  defp restore_env(key, value), do: Application.put_env(:pinchflat, key, value)

  defp fixture(name) do
    Path.join([File.cwd!(), "test", "support", "scripts", "yt-dlp-mocks", name])
  end
end
