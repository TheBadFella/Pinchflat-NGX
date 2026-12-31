defmodule Pinchflat.YoutubeBrowser.ProviderTest do
  use ExUnit.Case, async: false

  alias Pinchflat.YoutubeBrowser.Provider.YtDlp

  setup do
    previous = Application.get_env(:pinchflat, :yt_dlp_executable)
    path = Path.join(System.tmp_dir!(), "browse-provider-#{System.unique_integer([:positive])}.py")

    File.write!(path, """
    #!/usr/bin/env python3
    import json, sys, time
    query = sys.argv[-1]
    if query == 'drip':
        for _ in range(50):
            print(' ', flush=True)
            time.sleep(0.02)
    elif query == 'https://www.youtube.com/watch?v=dQw4w9WgXcQ':
        if '--dump-single-json' in sys.argv:
            # Full dumps can carry ~11 MB of automatic_captions (#404)
            print(json.dumps({'id': 'dQw4w9WgXcQ', 'automatic_captions': 'x' * (9 * 1024 * 1024)}))
        else:
            print(json.dumps({'id': 'dQw4w9WgXcQ', 'title': 'Exact video'}))
    elif query.endswith(':botcheck'):
        print('WARNING: unrelated', file=sys.stderr)
        print("ERROR: [youtube] abc: Sign in to confirm you're not a bot", file=sys.stderr)
        sys.exit(1)
    elif query.endswith(':silent'):
        sys.exit(2)
    elif query.endswith(':array'):
        print('[]')
    elif query.endswith(':bad_entries'):
        print('{"entries": "invalid"}')
    else:
        print(json.dumps({'entries': []}))
    """)

    File.chmod!(path, 0o755)
    Application.put_env(:pinchflat, :yt_dlp_executable, path)

    on_exit(fn ->
      Application.put_env(:pinchflat, :yt_dlp_executable, previous)
      File.rm(path)
    end)

    :ok
  end

  test "fetches video details from its canonical URL rather than a text search" do
    assert {:ok, %{id: "dQw4w9WgXcQ", title: "Exact video"}} =
             YtDlp.get_video_details("dQw4w9WgXcQ")
  end

  test "continuous output cannot extend the overall deadline" do
    started = System.monotonic_time(:millisecond)
    assert {:error, :timeout} = YtDlp.execute_cmd(["drip"], timeout: 100)
    assert System.monotonic_time(:millisecond) - started < 500
  end

  test "a failed command returns yt-dlp's error line, or the exit status without one" do
    assert {:error, "ERROR: [youtube] abc: Sign in to confirm you're not a bot"} = YtDlp.search_videos("botcheck")
    assert {:error, {:exit_status, 2}} = YtDlp.search_videos("silent")
  end

  test "JSON arrays are rejected without raising" do
    assert {:error, :malformed_json_output} = YtDlp.search_videos("array")
  end

  test "malformed entry containers are rejected without raising" do
    assert {:error, :malformed_json_output} = YtDlp.search_videos("bad_entries")
  end

  test "channel preview rejects unrelated URLs and malformed canonical identities" do
    for input <- [
          "https://localhost/private",
          "https://www.youtube.com/redirect?q=http://localhost",
          "UCbad/../../redirect",
          "@bad?url=http://localhost",
          "https://user:pass@www.youtube.com/channel/UCvalid"
        ] do
      assert {:error, :invalid_channel} = YtDlp.get_channel_preview(input)
    end
  end

  test "passes the packaged QuickJS runtime to browse commands" do
    capture = Path.join(System.tmp_dir!(), "browse-args-#{System.unique_integer([:positive])}.txt")
    script = Path.join([File.cwd!(), "test", "support", "scripts", "yt-dlp-mocks", "browse_capture_args.py"])
    File.chmod!(script, 0o755)

    previous_qjs = Application.get_env(:pinchflat, :qjs_executable)
    Application.put_env(:pinchflat, :yt_dlp_executable, script)
    Application.put_env(:pinchflat, :qjs_executable, "/usr/local/bin/qjs")
    System.put_env("BROWSE_ARGS_FILE", capture)

    on_exit(fn ->
      if previous_qjs,
        do: Application.put_env(:pinchflat, :qjs_executable, previous_qjs),
        else: Application.delete_env(:pinchflat, :qjs_executable)

      System.delete_env("BROWSE_ARGS_FILE")
      File.rm(capture)
    end)

    assert {:ok, []} = YtDlp.search_videos("anything")

    args = capture |> File.read!() |> String.split("\n")
    runtime_index = Enum.find_index(args, &(&1 == "--js-runtimes"))

    assert "--no-js-runtimes" in args
    assert is_integer(runtime_index)
    assert Enum.at(args, runtime_index + 1) == "quickjs:/usr/local/bin/qjs"
  end
end
