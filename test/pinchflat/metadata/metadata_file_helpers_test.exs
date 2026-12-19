defmodule Pinchflat.Metadata.MetadataFileHelpersTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Metadata.MetadataFileHelpers, as: Helpers

  setup do
    media_item = Repo.preload(media_item_fixture(), :source)

    {:ok, %{media_item: media_item}}
  end

  describe "metadata_directory_for/1" do
    test "returns the metadata directory for the given record", %{media_item: media_item} do
      base_metadata_directory = Application.get_env(:pinchflat, :metadata_directory)

      metadata_directory = Helpers.metadata_directory_for(media_item)

      assert metadata_directory == Path.join([base_metadata_directory, "media_items", "#{media_item.id}"])
    end
  end

  describe "compress_and_store_metadata_for/2" do
    test "returns the filepath", %{media_item: media_item} do
      metadata_map = %{"foo" => "bar"}

      filepath = Helpers.compress_and_store_metadata_for(media_item, metadata_map)

      assert filepath =~ ~r{/media_items/#{media_item.id}/metadata.json.gz}
    end

    test "creates folder structure based on passed record", %{media_item: media_item} do
      metadata_map = %{"foo" => "bar"}

      filepath = Helpers.compress_and_store_metadata_for(media_item, metadata_map)

      assert File.exists?(Path.dirname(filepath))
    end

    test "stores it as compressed JSON", %{media_item: media_item} do
      metadata_map = %{"foo" => "bar"}

      filepath = Helpers.compress_and_store_metadata_for(media_item, metadata_map)
      {:ok, json} = File.open(filepath, [:read, :compressed], &IO.read(&1, :eof))

      assert json == Phoenix.json_library().encode!(metadata_map)
    end
  end

  describe "read_compressed_metadata/1" do
    test "returns the compressed and decoded metadata", %{media_item: media_item} do
      metadata_map = %{"foo" => "bar"}

      filepath = Helpers.compress_and_store_metadata_for(media_item, metadata_map)
      {:ok, decoded_json} = Helpers.read_compressed_metadata(filepath)

      assert decoded_json == metadata_map
    end

    test "round-trips non-ASCII characters without mangling them", %{media_item: media_item} do
      # Regression: reading via a latin1 IO device double-encoded UTF-8, so an
      # emoji title came back as mojibake and flowed into rendered filepaths
      metadata_map = %{"title" => "EPISODE 100!!! Our SEXIEST Reveal Yet 🔥"}

      filepath = Helpers.compress_and_store_metadata_for(media_item, metadata_map)
      {:ok, decoded_json} = Helpers.read_compressed_metadata(filepath)

      assert decoded_json == metadata_map
    end
  end

  describe "download_and_store_thumbnail_for/2" do
    test "returns the filepath", %{media_item: media_item} do
      stub(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""} end)

      filepath = Helpers.download_and_store_thumbnail_for(media_item)

      assert filepath =~ ~r{/media_items/#{media_item.id}/thumbnail.jpg}
    end

    test "calls yt-dlp with the expected options", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn url, :download_thumbnail, opts, ot, _addl ->
        assert url == media_item.original_url
        assert ot == "after_move:%()j"

        assert opts == [
                 :no_simulate,
                 :skip_download,
                 :write_thumbnail,
                 convert_thumbnail: "jpg",
                 output: "/tmp/test/metadata/media_items/#{media_item.id}/thumbnail.%(ext)s"
               ]

        {:ok, ""}
      end)

      Helpers.download_and_store_thumbnail_for(media_item)
    end

    test "stores webp thumbnail when profile thumbnail_format is webp", %{media_item: media_item} do
      media_item = Repo.preload(media_item, [source: :media_profile], force: true)
      {:ok, _} = Pinchflat.Profiles.update_media_profile(media_item.source.media_profile, %{thumbnail_format: :webp})
      media_item = Repo.preload(media_item, [source: :media_profile], force: true)

      expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, opts, _ot, _addl ->
        assert {:convert_thumbnail, "webp"} in opts
        {:ok, ""}
      end)

      filepath = Helpers.download_and_store_thumbnail_for(media_item)
      assert filepath =~ ~r{/media_items/#{media_item.id}/thumbnail.webp$}
    end

    test "preserves native thumbnail format when profile thumbnail_format is native", %{media_item: media_item} do
      media_item = Repo.preload(media_item, [source: :media_profile], force: true)
      {:ok, _} = Pinchflat.Profiles.update_media_profile(media_item.source.media_profile, %{thumbnail_format: :native})
      media_item = Repo.preload(media_item, [source: :media_profile], force: true)
      dir = Helpers.metadata_directory_for(media_item)
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
      native_path = Path.join(dir, "thumbnail.webp")

      expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, opts, _ot, _addl ->
        refute Keyword.has_key?(opts, :convert_thumbnail)
        File.write!(native_path, "webp-bytes")
        {:ok, ""}
      end)

      on_exit(fn -> File.rm_rf(dir) end)

      assert Helpers.download_and_store_thumbnail_for(media_item) == native_path
    end

    test "returns nil if yt-dlp fails", %{media_item: media_item} do
      stub(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, _addl -> {:error, "error"} end)

      filepath = Helpers.download_and_store_thumbnail_for(media_item)

      assert filepath == nil
    end
  end

  describe "download_and_store_thumbnail_for/2 when testing cookie usage" do
    test "retries authentication failures once with When Needed cookies" do
      source = source_fixture(%{cookie_behaviour: :when_needed})
      item = Repo.preload(media_item_fixture(%{source_id: source.id}), :source)

      for message <- ["Sign in to confirm your age", "This video is available to this channel's members"] do
        expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, extra ->
          refute extra[:use_cookies]
          {:error, message, 1}
        end)

        expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, extra ->
          assert extra[:use_cookies]
          {:ok, ""}
        end)

        assert Helpers.download_and_store_thumbnail_for(item) =~ "/media_items/#{item.id}/thumbnail.jpg"
      end
    end

    test "returns nil when authenticated recovery also fails" do
      source = source_fixture(%{cookie_behaviour: :when_needed})
      item = Repo.preload(media_item_fixture(%{source_id: source.id}), :source)

      expect(YtDlpRunnerMock, :run, 2, fn _url, :download_thumbnail, _opts, _ot, _extra ->
        {:error, "Sign in to confirm your age", 1}
      end)

      assert Helpers.download_and_store_thumbnail_for(item) == nil
    end

    for {policy, client, message} <- [
          {:disabled, nil, "Sign in to confirm your age"},
          {:all_operations, nil, "Sign in to confirm your age"},
          {:when_needed, :android, "Sign in to confirm your age"},
          {:when_needed, nil, "HTTP Error 429: Too Many Requests"},
          {:when_needed, nil, "Network is unreachable"}
        ] do
      test "does not retry #{policy}/#{client} on #{message}" do
        source = source_fixture(%{cookie_behaviour: unquote(policy)})
        item = Repo.preload(media_item_fixture(%{source_id: source.id}), :source)
        item = put_in(item.source.player_client, unquote(client))

        expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, _extra ->
          {:error, unquote(message), 1}
        end)

        assert Helpers.download_and_store_thumbnail_for(item) == nil
      end
    end

    test "sets use_cookies if the source uses cookies" do
      expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, addl ->
        assert {:use_cookies, true} in addl
        {:ok, ""}
      end)

      source = source_fixture(%{cookie_behaviour: :all_operations})
      media_item = Repo.preload(media_item_fixture(%{source_id: source.id}), :source)

      Helpers.download_and_store_thumbnail_for(media_item)
    end

    test "does not set use_cookies if the source uses cookies when needed" do
      expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, addl ->
        assert {:use_cookies, false} in addl
        {:ok, ""}
      end)

      source = source_fixture(%{cookie_behaviour: :when_needed})
      media_item = Repo.preload(media_item_fixture(%{source_id: source.id}), :source)

      Helpers.download_and_store_thumbnail_for(media_item)
    end

    test "does not set use_cookies if the source does not use cookies" do
      expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, _opts, _ot, addl ->
        assert {:use_cookies, false} in addl
        {:ok, ""}
      end)

      source = source_fixture(%{cookie_behaviour: :disabled})
      media_item = Repo.preload(media_item_fixture(%{source_id: source.id}), :source)

      Helpers.download_and_store_thumbnail_for(media_item)
    end
  end

  describe "parse_upload_date/1" do
    test "returns a datetime from the given metadata upload date" do
      upload_date = "20210101"

      assert Helpers.parse_upload_date(upload_date) == ~U[2021-01-01 00:00:00Z]
    end
  end

  describe "series_directory_from_media_filepath/1" do
    test "returns base series directory if filepaths are setup as expected" do
      good_filepaths = [
        "/media/season1/episode.mp4",
        "/media/season 1/episode.mp4",
        "/media/season.1/episode.mp4",
        "/media/season_1/episode.mp4",
        "/media/season-1/episode.mp4",
        "/media/SEASON 1/episode.mp4",
        "/media/SEASON.1/episode.mp4",
        "/media/s1/episode.mp4",
        "/media/s.1/episode.mp4",
        "/media/s_1/episode.mp4",
        "/media/s-1/episode.mp4",
        "/media/s 1/episode.mp4",
        "/media/S1/episode.mp4",
        "/media/S.1/episode.mp4"
      ]

      for filepath <- good_filepaths do
        assert {:ok, "/media"} = Helpers.series_directory_from_media_filepath(filepath)
      end
    end

    test "returns an error if the season filepath can't be determined" do
      bad_filepaths = [
        "/media/1/episode.mp4",
        "/media/(s1)/episode.mp4",
        "/media/episode.mp4",
        "/media/s1e1/episode.mp4",
        "/media/s1 e1/episode.mp4",
        "/media/s1 (something else)/episode.mp4",
        "/media/season1e1/episode.mp4",
        "/media/season1 e1/episode.mp4",
        "/media/seasoning1/episode.mp4",
        "/media/season/episode.mp4",
        "/media/series1/episode.mp4",
        "/media/s/episode.mp4",
        "/media/foo",
        "/media/bar/"
      ]

      for filepath <- bad_filepaths do
        assert {:error, :indeterminable} = Helpers.series_directory_from_media_filepath(filepath)
      end
    end
  end

  describe "season_and_episode_from_media_filepath/1" do
    test "returns a season and episode if one can be determined" do
      assert {:ok, {"1", "2"}} = Helpers.season_and_episode_from_media_filepath("/foo/s1e2 - test.mp4")
      assert {:ok, {"1", "2"}} = Helpers.season_and_episode_from_media_filepath("/foo/S1E2 - test.mp4")
      assert {:ok, {"001", "002"}} = Helpers.season_and_episode_from_media_filepath("/foo/s001e002 - test.mp4")
      assert {:ok, {"1", "2"}} = Helpers.season_and_episode_from_media_filepath("/foo/s1e2bar - test.mp4")
      assert {:ok, {"1", "2"}} = Helpers.season_and_episode_from_media_filepath("/foo/bar s1e2 - test.mp4")
    end

    test "returns an error if a season and episode can't be determined" do
      assert {:error, :indeterminable} = Helpers.season_and_episode_from_media_filepath("/foo/test.mp4")
      assert {:error, :indeterminable} = Helpers.season_and_episode_from_media_filepath("/foo/s1 - test.mp4")
      assert {:error, :indeterminable} = Helpers.season_and_episode_from_media_filepath("/foo/s1e - test.mp4")
      assert {:error, :indeterminable} = Helpers.season_and_episode_from_media_filepath("/foo/s1etest.mp4")
    end
  end

  describe "download_and_store_thumbnail_for/2 incoming suffix" do
    test "returns the canonical thumbnail path even when writing with an incoming suffix" do
      source = source_fixture()

      item =
        media_item_fixture(%{
          source_id: source.id,
          media_id: "thumb_incoming_test",
          media_filepath: "/tmp/test/media/thumb_incoming_test.mp4"
        })
        |> Pinchflat.Repo.preload([:metadata, source: :media_profile])

      expect(YtDlpRunnerMock, :run, fn _url, :download_thumbnail, command_opts, _template, _addl ->
        assert String.ends_with?(command_opts[:output], ".pinchflat-incoming-123")
        {:ok, ""}
      end)

      path = Helpers.download_and_store_thumbnail_for(item, suffix: ".pinchflat-incoming-123")
      assert String.ends_with?(path, "thumbnail.jpg")
      refute String.contains?(path, ".pinchflat-incoming-")
    end
  end
end
