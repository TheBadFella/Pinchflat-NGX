defmodule Pinchflat.Metadata.SourceMetadataStorageWorkerTest do
  use Pinchflat.DataCase

  import Pinchflat.SourcesFixtures
  import Pinchflat.ProfilesFixtures

  alias Pinchflat.Sources
  alias Pinchflat.Settings
  alias Pinchflat.Metadata.MetadataFileHelpers
  alias Pinchflat.Metadata.SourceMetadataStorageWorker

  @members_only_error "ERROR: [youtube] 6k10GWVyk4M: This video is available to this channel's members on level: VIP Member!"

  describe "kickoff_with_task/1" do
    test "enqueues a new worker for the source" do
      source = source_fixture()

      assert {:ok, _} = SourceMetadataStorageWorker.kickoff_with_task(source)

      assert_enqueued(worker: SourceMetadataStorageWorker, args: %{"id" => source.id})
    end

    test "creates a new task for the source" do
      source = source_fixture()

      assert {:ok, task} = SourceMetadataStorageWorker.kickoff_with_task(source)

      assert task.source_id == source.id
    end
  end

  describe "perform/1" do
    test "empty playlist metadata preserves an existing series directory" do
      directory = Path.join(Application.get_env(:pinchflat, :media_directory), "existing-playlist")

      source =
        source_fixture(%{
          original_url: "https://www.youtube.com/playlist?list=WL",
          collection_type: :playlist,
          collection_id: "WL",
          series_directory: directory
        })

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _template, _addl ->
          {:ok, ""}

        _url, :get_source_metadata, _opts, _template, _addl ->
          {:ok, Jason.encode!(%{_type: "playlist", id: "WL", title: "Watch Later", entries: []})}
      end)

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
      assert Repo.reload(source).series_directory == directory
    end

    test "stores metadata for a standalone video without playlist output" do
      video_id = "dQw4w9WgXcQ"

      source =
        source_fixture(%{
          collection_type: :video,
          source_type: :video,
          collection_id: video_id,
          original_url: "https://www.youtube.com/watch?v=#{video_id}"
        })

      expect(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _template, _addl ->
          {:ok, Jason.encode!(%{id: video_id, title: "Owned video", filename: "/tmp/test/media/owned-video.mp4"})}
      end)

      expect(YtDlpRunnerMock, :run, fn
        _url, :get_source_metadata, opts, template, _addl ->
          assert :no_playlist in opts
          assert template == "%()j"
          {:ok, ~s({"id":"dQw4w9WgXcQ","title":"Owned video","description":"Owned video metadata"})}
      end)

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
      updated = Sources.get_source!(source.id)
      assert updated.custom_name == "Owned video"
      assert updated.description == "Owned video metadata"
    end

    test "won't call itself in an infinite loop" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:ok, "{}"}
      end)

      source = source_fixture()

      perform_job(SourceMetadataStorageWorker, %{id: source.id})

      assert [] = all_enqueued(worker: SourceMetadataStorageWorker)
    end

    test "does not blow up if the record doesn't exist" do
      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: 0})
    end

    test "returns an error if yt-dlp metadata cannot be decoded" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:ok, ""}
      end)

      source = source_fixture()

      assert {:error, :source_metadata_fetch_failed} =
               perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end
  end

  describe "perform/1 when the metadata fetch hits unavailable media" do
    test "completes without crashing when ignore_unavailable_media is enabled" do
      Settings.set(ignore_unavailable_media: true)

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:error, @members_only_error, 1}
      end)

      source = source_fixture()

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "completes without crashing when the details fetch also hits unavailable media" do
      Settings.set(ignore_unavailable_media: true)

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:error, @members_only_error, 1}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:error, @members_only_error, 1}
      end)

      source = source_fixture(%{series_directory: nil})

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
      refute Repo.reload(source).series_directory
    end

    test "preserves existing populated metadata and series directory when ignore_unavailable_media is enabled" do
      Settings.set(ignore_unavailable_media: true)

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:error, @members_only_error, 1}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:error, @members_only_error, 1}
      end)

      source =
        source_fixture(%{
          series_directory: "/downloads/Preserved Channel",
          nfo_filepath: "/downloads/Preserved Channel/tvshow.nfo",
          custom_name: "Original Preserved Name",
          custom_name_locked: true,
          description: "Original Preserved Description"
        })
        |> Repo.preload([:metadata])

      metadata_filepath =
        MetadataFileHelpers.compress_and_store_metadata_for(source, %{
          "description" => "Original Preserved Description",
          "title" => "Original Title"
        })

      {:ok, _} = Pinchflat.Sources.update_source(source, %{metadata: %{metadata_filepath: metadata_filepath}})

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})

      reloaded = Repo.preload(Repo.reload(source), [:metadata])
      assert reloaded.series_directory == "/downloads/Preserved Channel"
      assert reloaded.nfo_filepath == "/downloads/Preserved Channel/tvshow.nfo"
      assert reloaded.custom_name == "Original Preserved Name"
      assert reloaded.description == "Original Preserved Description"
      assert reloaded.metadata.metadata_filepath == metadata_filepath

      {:ok, decompressed} = MetadataFileHelpers.read_compressed_metadata(reloaded.metadata.metadata_filepath)
      assert decompressed["description"] == "Original Preserved Description"
      assert decompressed["title"] == "Original Title"
    end

    for details_unavailable <- [true, false] do
      test "preserves independent saved artifacts without a cache when details unavailable=#{details_unavailable}" do
        Settings.set(ignore_unavailable_media: true)
        details_unavailable = unquote(details_unavailable)

        stub(YtDlpRunnerMock, :run, fn
          _url, :get_source_details, _opts, _ot, _addl ->
            if details_unavailable,
              do: {:error, @members_only_error, 1},
              else: {:ok, source_details_return_fixture()}

          _url, :get_source_metadata, _opts, _ot, _addl ->
            {:error, @members_only_error, 1}
        end)

        directory =
          Path.join(
            Application.get_env(:pinchflat, :metadata_directory),
            "preserved-#{System.unique_integer([:positive])}"
          )

        File.mkdir_p!(directory)

        paths =
          Map.new([:nfo_filepath, :poster_filepath, :fanart_filepath, :banner_filepath], fn field ->
            path = Path.join(directory, Atom.to_string(field))
            File.write!(path, "saved artifact #{field}")
            {field, path}
          end)

        bytes = Map.new(paths, fn {_field, path} -> {path, File.read!(path)} end)

        on_exit(fn ->
          Enum.each(bytes, fn {path, _} -> File.rm(path) end)
          File.rmdir(directory)
        end)

        source =
          source_fixture(
            Map.merge(paths, %{
              series_directory: directory,
              custom_name: "Saved source",
              custom_name_locked: false,
              description: "Saved description",
              enabled: false
            })
          )
          |> Repo.preload(:metadata)

        assert is_nil(source.metadata)

        before =
          Map.take(source, [
            :uuid,
            :series_directory,
            :nfo_filepath,
            :poster_filepath,
            :fanart_filepath,
            :banner_filepath,
            :custom_name,
            :custom_name_locked,
            :description,
            :description_locked,
            :enabled
          ])

        assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
        reloaded = Repo.preload(Repo.reload!(source), :metadata)
        assert Map.take(reloaded, Map.keys(before)) == before
        assert {:ok, %{}} = MetadataFileHelpers.read_compressed_metadata(reloaded.metadata.metadata_filepath)
        Enum.each(bytes, fn {path, original} -> assert File.read!(path) == original end)
      end
    end

    test "fails cleanly (no crash) for unavailable media when the setting is disabled" do
      Settings.set(ignore_unavailable_media: false)

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:error, @members_only_error, 1}
      end)

      source = source_fixture()

      assert {:error, :source_metadata_fetch_failed} = perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "fails cleanly (no crash) for unrelated errors even when the setting is enabled" do
      Settings.set(ignore_unavailable_media: true)

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:error, "Some unrelated error", 1}
      end)

      source = source_fixture()

      assert {:error, :source_metadata_fetch_failed} = perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end
  end

  describe "perform/1 when yt-dlp returns an unparseable response" do
    test "fails cleanly (no crash) when the source metadata response can't be decoded" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        # An empty/truncated response - eg. after a yt-dlp behaviour change - fails to decode
        _url, :get_source_metadata, _opts, _ot, _addl -> {:ok, ""}
      end)

      source = source_fixture()

      assert {:error, :source_metadata_fetch_failed} = perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "fails cleanly (no crash) when the source details response can't be decoded" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, ""}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:ok, "{}"}
      end)

      source = source_fixture()

      assert {:error, :source_metadata_fetch_failed} = perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "completes (with no series directory) when the details response is valid JSON missing the filename" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, "{}"}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:ok, "{}"}
      end)

      source = source_fixture(%{series_directory: nil})

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
      refute Repo.reload(source).series_directory
    end
  end

  describe "perform/1 when testing attribute updates" do
    test "the source description is saved" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:ok, render_metadata(:channel_source_metadata)}
      end)

      source = source_fixture(%{description: nil})

      refute source.description
      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.preload(Repo.reload(source), :metadata)

      assert source.description == "This is a test file for Pinchflat"
    end

    test "an existing owner_channel_id is backfilled from the fetched metadata" do
      stub_metadata_refresh(%{"channel" => "Playlist owner", "channel_id" => "UCplaylistowner012345678"})

      source = source_fixture(%{collection_type: :playlist, owner_channel_id: nil})

      refute source.owner_channel_id
      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})

      assert Repo.reload!(source).owner_channel_id == "UCplaylistowner012345678"
    end

    test "an existing owner_channel_id is kept when the metadata has no channel_id" do
      stub_metadata_refresh(%{"channel" => "Playlist owner"})

      source = source_fixture(%{collection_type: :playlist, owner_channel_id: "UCkeptowner012345678901"})

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})

      assert Repo.reload!(source).owner_channel_id == "UCkeptowner012345678901"
    end

    test "unlocked name and description are refreshed" do
      stub_metadata_refresh(%{"channel" => "Refreshed Source", "description" => "Refreshed description"})
      source = source_fixture(%{custom_name: "Old Source", description: "Old description"})

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})

      source = Repo.reload!(source)
      assert source.custom_name == "Refreshed Source"
      assert source.description == "Refreshed description"
    end

    test "a locked name remains while an unlocked description refreshes" do
      stub_metadata_refresh(%{"channel" => "Refreshed Source", "description" => "Refreshed description"})
      source = source_fixture(%{custom_name: "Pinned Source", custom_name_locked: true, description: "Old description"})

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})

      source = Repo.reload!(source)
      assert source.custom_name == "Pinned Source"
      assert source.description == "Refreshed description"
    end

    test "a locked description remains while an unlocked name refreshes" do
      stub_metadata_refresh(%{"channel" => "Refreshed Source", "description" => "Refreshed description"})
      source = source_fixture(%{custom_name: "Old Source", description: "Pinned description", description_locked: true})

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})

      source = Repo.reload!(source)
      assert source.custom_name == "Refreshed Source"
      assert source.description == "Pinned description"
    end

    test "both locked fields remain unchanged" do
      stub_metadata_refresh(%{"channel" => "Refreshed Source", "description" => "Refreshed description"})

      source =
        source_fixture(%{
          custom_name: "Pinned Source",
          custom_name_locked: true,
          description: "Pinned description",
          description_locked: true
        })

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})

      source = Repo.reload!(source)
      assert source.custom_name == "Pinned Source"
      assert source.description == "Pinned description"
      assert source.custom_name_locked
      assert source.description_locked
    end

    test "unlocking a field allows the next refresh to update it" do
      stub_metadata_refresh(%{"channel" => "Refreshed Source", "description" => "Refreshed description"})
      source = source_fixture(%{custom_name: "Pinned Source", custom_name_locked: true})

      assert {:ok, source} = Sources.update_source(source, %{custom_name_locked: false})
      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})

      source = Repo.reload!(source)
      assert source.custom_name == "Refreshed Source"
      refute source.custom_name_locked
    end

    test "a user can edit a locked field" do
      source = source_fixture(%{custom_name_locked: true, description_locked: true})

      assert {:ok, source} =
               Sources.update_source(source, %{
                 custom_name: "User Name",
                 description: "User description"
               })

      assert source.custom_name == "User Name"
      assert source.description == "User description"
      assert source.custom_name_locked
      assert source.description_locked
    end

    test "a failed refresh preserves metadata values and lock state" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:error, "metadata unavailable", 1}
      end)

      source =
        source_fixture(%{custom_name: "Existing Source", custom_name_locked: true, description: "Existing description"})

      assert {:error, :source_metadata_fetch_failed} = perform_job(SourceMetadataStorageWorker, %{id: source.id})

      source = Repo.reload!(source)
      assert source.custom_name == "Existing Source"
      assert source.description == "Existing description"
      assert source.custom_name_locked
      refute source.description_locked
    end
  end

  describe "perform/1 when testing metadata storage" do
    test "sets metadata location for source" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:ok, "{}"}
      end)

      source = Repo.preload(source_fixture(), :metadata)

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.preload(Repo.reload(source), :metadata)

      assert source.metadata.metadata_filepath

      File.rm!(source.metadata.metadata_filepath)
    end

    test "fetches and stores returned metadata for source" do
      source = source_fixture()
      file_contents = Phoenix.json_library().encode!(%{"title" => "test"})

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:ok, file_contents}
      end)

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.preload(Repo.reload(source), :metadata)
      {:ok, metadata} = MetadataFileHelpers.read_compressed_metadata(source.metadata.metadata_filepath)

      assert metadata == %{"title" => "test"}
    end

    test "sets metadata image location for source" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:ok, render_metadata(:channel_source_metadata)}
      end)

      source = source_fixture()

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.preload(Repo.reload(source), :metadata)

      assert source.metadata.fanart_filepath
      assert source.metadata.poster_filepath
      assert source.metadata.banner_filepath

      Sources.delete_source(source, delete_files: true)
    end

    test "stores metadata images for source" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl -> {:ok, source_details_return_fixture()}
        _url, :get_source_metadata, _opts, _ot, _addl -> {:ok, render_metadata(:channel_source_metadata)}
      end)

      source = source_fixture()

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.preload(Repo.reload(source), :metadata)

      assert File.exists?(source.metadata.fanart_filepath)
      assert File.exists?(source.metadata.poster_filepath)
      assert File.exists?(source.metadata.banner_filepath)

      Sources.delete_source(source, delete_files: true)
    end
  end

  describe "perform/1 when testing source image downloading" do
    test "downloads and stores source images" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          filename = Path.join([Application.get_env(:pinchflat, :media_directory), "Season 1", "bar.mp4"])

          {:ok, source_details_return_fixture(%{filename: filename})}

        _url, :get_source_metadata, opts, _ot, _addl ->
          assert {:convert_thumbnails, "jpg"} in opts

          {:ok, render_metadata(:channel_source_metadata)}
      end)

      profile = media_profile_fixture(%{download_source_images: true})
      source = source_fixture(media_profile_id: profile.id)

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.reload(source)

      assert source.fanart_filepath
      assert source.poster_filepath
      assert source.banner_filepath

      assert File.exists?(source.fanart_filepath)
      assert File.exists?(source.poster_filepath)
      assert File.exists?(source.banner_filepath)

      Sources.delete_source(source, delete_files: true)
    end

    test "calls one set of yt-dlp metadata opts for channels" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          {:ok, source_details_return_fixture()}

        _url, :get_source_metadata, opts, _ot, _addl ->
          assert {:playlist_items, 0} in opts
          assert :write_all_thumbnails in opts

          {:ok, render_metadata(:channel_source_metadata)}
      end)

      profile = media_profile_fixture(%{download_source_images: true})
      source = source_fixture(media_profile_id: profile.id, collection_type: :channel)

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "calls another set of yt-dlp metadata opts for playlists" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          {:ok, source_details_return_fixture()}

        _url, :get_source_metadata, opts, _ot, _addl ->
          assert {:playlist_items, 1} in opts
          assert :write_thumbnail in opts

          {:ok, render_metadata(:channel_source_metadata)}
      end)

      profile = media_profile_fixture(%{download_source_images: true})
      source = source_fixture(media_profile_id: profile.id, collection_type: :playlist)

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "does not store source images if the profile is not set to" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          filename = Path.join([Application.get_env(:pinchflat, :media_directory), "Season 1", "bar.mp4"])

          {:ok, source_details_return_fixture(%{filename: filename})}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, render_metadata(:channel_source_metadata)}
      end)

      profile = media_profile_fixture(%{download_source_images: false})
      source = source_fixture(media_profile_id: profile.id)

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.reload(source)

      refute source.fanart_filepath
      refute source.poster_filepath
      refute source.banner_filepath
    end

    test "does not store source images if the series directory cannot be determined" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          filename = Path.join([Application.get_env(:pinchflat, :media_directory), "foo", "bar.mp4"])

          {:ok, source_details_return_fixture(%{filename: filename})}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, render_metadata(:channel_source_metadata)}
      end)

      profile = media_profile_fixture(%{download_source_images: true})
      source = source_fixture(media_profile_id: profile.id)

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.reload(source)

      refute source.fanart_filepath
      refute source.poster_filepath
      refute source.banner_filepath
    end

    test "sets use_cookies if the source uses cookies" do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          {:ok, source_details_return_fixture()}

        _url, :get_source_metadata, _opts, _ot, addl ->
          assert {:use_cookies, true} in addl
          {:ok, render_metadata(:channel_source_metadata)}
      end)

      profile = media_profile_fixture(%{download_source_images: true})
      source = source_fixture(media_profile_id: profile.id, cookie_behaviour: :all_operations)

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "does not set use_cookies if the source uses cookies when needed" do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          {:ok, source_details_return_fixture()}

        _url, :get_source_metadata, _opts, _ot, addl ->
          assert {:use_cookies, false} in addl
          {:ok, render_metadata(:channel_source_metadata)}
      end)

      profile = media_profile_fixture(%{download_source_images: true})
      source = source_fixture(media_profile_id: profile.id, cookie_behaviour: :when_needed)

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "does not set use_cookies if the source does not use cookies" do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          {:ok, source_details_return_fixture()}

        _url, :get_source_metadata, _opts, _ot, addl ->
          assert {:use_cookies, false} in addl
          {:ok, render_metadata(:channel_source_metadata)}
      end)

      profile = media_profile_fixture(%{download_source_images: true})
      source = source_fixture(media_profile_id: profile.id, cookie_behaviour: :disabled)

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end
  end

  describe "perform/1 when determining the series_directory" do
    test "sets the series directory based on the returned media filepath" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          filename = Path.join([Application.get_env(:pinchflat, :media_directory), "Season 1", "bar.mp4"])

          {:ok, source_details_return_fixture(%{filename: filename})}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, "{}"}
      end)

      source = source_fixture(%{series_directory: nil})
      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.reload(source)

      assert source.series_directory
    end

    test "does not set the series directory if it cannot be determined" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          filename = Path.join([Application.get_env(:pinchflat, :media_directory), "foo", "bar.mp4"])

          {:ok, source_details_return_fixture(%{filename: filename})}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, "{}"}
      end)

      source = source_fixture(%{series_directory: nil})
      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.reload(source)

      refute source.series_directory
    end

    test "sets use_cookies if the source is set to use cookies" do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_source_details, _opts, _ot, addl ->
          assert {:use_cookies, true} in addl
          {:ok, source_details_return_fixture()}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, "{}"}
      end)

      source = source_fixture(%{series_directory: nil, cookie_behaviour: :all_operations})
      perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "does not set use_cookies if the source uses cookies when needed" do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_source_details, _opts, _ot, addl ->
          assert {:use_cookies, false} in addl
          {:ok, source_details_return_fixture()}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, "{}"}
      end)

      source = source_fixture(%{series_directory: nil, cookie_behaviour: :when_needed})
      perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "does not set use_cookies if the source is not set to use cookies" do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_source_details, _opts, _ot, addl ->
          assert {:use_cookies, false} in addl
          {:ok, source_details_return_fixture()}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, "{}"}
      end)

      source = source_fixture(%{series_directory: nil, cookie_behaviour: :disabled})
      perform_job(SourceMetadataStorageWorker, %{id: source.id})
    end

    test "stores real channel ID series_directory with reporter template when playlist_channel_id is returned" do
      template =
        "/youtube/{{ channel }} [{{ channel_id }}]/Season {{ upload_year }}/{{ upload_yyyy_mm_dd }} - {{ title }} [{{ id }}].{{ ext }}"

      profile = media_profile_fixture(%{output_path_template: template})

      source =
        source_fixture(%{
          series_directory: nil,
          media_profile_id: profile.id,
          collection_type: :channel,
          collection_id: "UC411",
          owner_channel_id: "UC411"
        })

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, opts, _ot, _addl ->
          output = Keyword.fetch!(opts, :output)
          assert output =~ "%(channel,playlist_channel)S"
          assert output =~ "%(channel_id,playlist_channel_id)S"

          filename =
            Path.join([
              Application.get_env(:pinchflat, :media_directory),
              "youtube",
              "Channel Name [UC411]",
              "Season 2024",
              "2024-01-01 - First Video [vid1].mp4"
            ])

          {:ok,
           Jason.encode!(%{
             playlist_channel: "Channel Name",
             playlist_channel_id: "UC411",
             playlist_id: "UC411",
             playlist_title: "Channel Name - Videos",
             filename: filename
           })}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, Jason.encode!(%{"channel" => "Channel Name", "channel_id" => "UC411"})}
      end)

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
      reloaded = Repo.reload!(source)

      assert reloaded.series_directory ==
               Path.join([Application.get_env(:pinchflat, :media_directory), "youtube", "Channel Name [UC411]"])
    end

    test "falls back to downloaded item prediction when source details still render NA" do
      template =
        "/youtube/{{ channel }} [{{ channel_id }}]/Season {{ upload_year }}/{{ upload_yyyy_mm_dd }} - {{ title }} [{{ id }}].{{ ext }}"

      profile = media_profile_fixture(%{output_path_template: template})

      source =
        source_fixture(%{
          series_directory: nil,
          media_profile_id: profile.id,
          collection_type: :channel,
          collection_id: "UC411",
          owner_channel_id: "UC411"
        })

      media_item =
        Pinchflat.MediaFixtures.media_item_fixture(%{
          source_id: source.id,
          media_id: "vid411",
          title: "First Video",
          media_filepath:
            Path.join([
              Application.get_env(:pinchflat, :media_directory),
              "youtube",
              "Channel Name [UC411]",
              "Season 2024",
              "2024-01-01 - First Video [vid411].mp4"
            ])
        })

      metadata_filepath =
        MetadataFileHelpers.compress_and_store_metadata_for(media_item, %{
          "id" => "vid411",
          "title" => "First Video",
          "channel" => "Channel Name",
          "channel_id" => "UC411",
          "upload_date" => "20240101"
        })

      {:ok, _} =
        media_item
        |> Repo.preload(:metadata)
        |> Pinchflat.Media.update_media_item(%{
          metadata: %{
            metadata_filepath: metadata_filepath,
            thumbnail_filepath: media_item.thumbnail_filepath || "/tmp/test/thumb.jpg"
          }
        })

      na_filename =
        Path.join([
          Application.get_env(:pinchflat, :media_directory),
          "youtube",
          "Channel Name [NA]",
          "Season 2024",
          "2024-01-01 - First Video [vid411].mp4"
        ])

      predicted_filename =
        Path.join([
          Application.get_env(:pinchflat, :media_directory),
          "youtube",
          "Channel Name [UC411]",
          "Season 2024",
          "2024-01-01 - First Video [vid411].mp4"
        ])

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          {:ok, Jason.encode!(%{channel: "Channel Name", playlist_id: "UC411", filename: na_filename})}

        _url, :predict_filepath_from_metadata, _opts, _ot, _addl ->
          {:ok, Jason.encode!(%{filename: predicted_filename})}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, Jason.encode!(%{"channel" => "Channel Name", "channel_id" => "UC411"})}
      end)

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
      reloaded = Repo.reload!(source)

      assert reloaded.series_directory ==
               Path.join([Application.get_env(:pinchflat, :media_directory), "youtube", "Channel Name [UC411]"])
    end

    test "does not store an NA series_directory when no downloaded item exists" do
      template =
        "/youtube/{{ channel }} [{{ channel_id }}]/Season {{ upload_year }}/{{ upload_yyyy_mm_dd }} - {{ title }} [{{ id }}].{{ ext }}"

      profile = media_profile_fixture(%{output_path_template: template})
      source = source_fixture(%{series_directory: nil, media_profile_id: profile.id})

      na_filename =
        Path.join([
          Application.get_env(:pinchflat, :media_directory),
          "youtube",
          "Channel Name [NA]",
          "Season 2024",
          "2024-01-01 - First Video [vid411].mp4"
        ])

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          {:ok, Jason.encode!(%{channel: "Channel Name", playlist_id: "UC411", filename: na_filename})}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, Jason.encode!(%{"channel" => "Channel Name", "channel_id" => "UC411"})}
      end)

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
      refute Repo.reload!(source).series_directory
    end

    @tag :tmp_dir
    test "end-to-end: indexing, downloading one item, and running metadata worker place artwork, NFO, and video in the same channel ID folder",
         %{tmp_dir: tmp_dir} do
      template =
        "/youtube/{{ channel }} [{{ channel_id }}]/Season {{ upload_year }}/{{ upload_yyyy_mm_dd }} - {{ title }} [{{ id }}].{{ ext }}"

      profile =
        media_profile_fixture(%{
          output_path_template: template,
          download_nfo: true,
          download_source_images: true
        })

      source =
        source_fixture(%{
          series_directory: nil,
          media_profile_id: profile.id,
          collection_type: :channel,
          collection_id: "UC411e2e",
          owner_channel_id: "UC411e2e",
          original_url: "https://www.youtube.com/@e2echannel/videos"
        })

      series_dir =
        Path.join([Application.get_env(:pinchflat, :media_directory), "youtube", "Channel Name [UC411e2e]"])

      video_path = Path.join([series_dir, "Season 2024", "2024-01-01 - First Video [e2evid1].mp4"])

      avatar = Path.join(tmp_dir, "avatar.jpg")
      fanart = Path.join(tmp_dir, "fanart.jpg")
      banner = Path.join(tmp_dir, "banner.jpg")
      File.write!(avatar, "avatar")
      File.write!(fanart, "fanart")
      File.write!(banner, "banner")

      stub(UserScriptRunnerMock, :run, fn _, _ -> {:ok, "", 0} end)

      stub(YtDlpRunnerMock, :run, fn
        _url, :get_media_attributes_for_collection, _opts, _ot, _addl ->
          {:ok,
           Jason.encode!(%{
             id: "e2evid1",
             title: "First Video",
             description: "desc",
             original_url: "https://www.youtube.com/watch?v=e2evid1",
             live_status: "not_live",
             aspect_ratio: 1.77,
             upload_date: "20240101",
             duration: 120,
             channel_id: "UC411e2e",
             filename: video_path
           })}

        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, ~s({"live_status":"not_live"})}

        _url, :download_thumbnail, opts, _ot, _addl ->
          thumb = opts |> Keyword.fetch!(:output) |> String.replace_suffix(".%(ext)s", ".jpg")
          Pinchflat.Utils.FilesystemUtils.write_p!(thumb, "thumb-bytes")
          {:ok, ""}

        _url, :download, _opts, _ot, _addl ->
          Pinchflat.Utils.FilesystemUtils.write_p!(video_path, "video-bytes")
          thumb_path = Path.rootname(video_path) <> ".jpg"
          Pinchflat.Utils.FilesystemUtils.write_p!(thumb_path, "thumb-bytes")

          {:ok,
           Jason.encode!(%{
             id: "e2evid1",
             title: "First Video",
             description: "desc",
             original_url: "https://www.youtube.com/watch?v=e2evid1",
             live_status: "not_live",
             aspect_ratio: 1.77,
             duration: 120,
             channel: "Channel Name",
             channel_id: "UC411e2e",
             upload_date: "20240101",
             _filename: video_path,
             filename: video_path,
             filepath: video_path,
             requested_downloads: [%{"filepath" => video_path}],
             thumbnails: [%{"filepath" => thumb_path}]
           })}

        _url, :get_source_details, _opts, _ot, _addl ->
          rendered_path =
            Path.join([
              Application.get_env(:pinchflat, :media_directory),
              "youtube",
              "Channel Name [UC411e2e]",
              "Season 2024",
              "2024-01-01 - First Video [e2evid1].mp4"
            ])

          {:ok,
           Jason.encode!(%{
             playlist_channel: "Channel Name",
             playlist_channel_id: "UC411e2e",
             playlist_id: "UC411e2e",
             playlist_title: "Channel Name - Videos",
             filename: rendered_path
           })}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok,
           Jason.encode!(%{
             "id" => "UC411e2e",
             "channel" => "Channel Name",
             "channel_id" => "UC411e2e",
             "title" => "Channel Name - Videos",
             "thumbnails" => [
               %{"id" => "avatar_uncropped", "filepath" => avatar},
               %{"id" => "banner_uncropped", "filepath" => banner},
               %{"id" => "banner_w", "width" => 1600, "height" => 400, "filepath" => fanart}
             ]
           })}
      end)

      assert {:ok, [media_attrs]} =
               Pinchflat.YtDlp.MediaCollection.get_media_attributes_for_collection(source.original_url)

      {:ok, media_item} =
        Pinchflat.Media.create_media_item(%{
          media_id: media_attrs.media_id,
          title: media_attrs.title,
          description: media_attrs.description,
          original_url: media_attrs.original_url,
          uploaded_at: media_attrs.uploaded_at,
          duration_seconds: media_attrs.duration_seconds,
          predicted_media_filepath: media_attrs.predicted_media_filepath,
          source_id: source.id
        })

      assert :ok = perform_job(Pinchflat.Downloading.MediaDownloadWorker, %{id: media_item.id})
      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})

      reloaded_source = Repo.reload!(source)
      reloaded_item = Repo.reload!(media_item)

      assert reloaded_source.series_directory == series_dir
      assert File.exists?(reloaded_item.media_filepath)
      assert String.starts_with?(reloaded_item.media_filepath, series_dir <> "/")
      assert reloaded_source.nfo_filepath == Path.join(series_dir, "tvshow.nfo")
      assert File.exists?(reloaded_source.nfo_filepath)
      assert reloaded_source.poster_filepath == Path.join(series_dir, "poster.jpg")
      assert File.exists?(reloaded_source.poster_filepath)
      assert reloaded_source.fanart_filepath == Path.join(series_dir, "fanart.jpg")
      assert File.exists?(reloaded_source.fanart_filepath)
      assert reloaded_source.banner_filepath == Path.join(series_dir, "banner.jpg")
      assert File.exists?(reloaded_source.banner_filepath)

      File.rm_rf!(series_dir)
    end
  end

  describe "perform/1 when storing the series NFO" do
    test "stores the NFO if specified" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          filename = Path.join([Application.get_env(:pinchflat, :media_directory), "Season 1", "bar.mp4"])

          {:ok, source_details_return_fixture(%{filename: filename})}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, "{}"}
      end)

      profile = media_profile_fixture(%{download_nfo: true})
      source = source_fixture(%{nfo_filepath: nil, media_profile_id: profile.id})
      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.reload(source)

      assert source.nfo_filepath
      assert source.nfo_filepath == Path.join([source.series_directory, "tvshow.nfo"])
      assert File.exists?(source.nfo_filepath)

      File.rm!(source.nfo_filepath)
    end

    test "titles the NFO with the channel name rather than the tab title" do
      stub_series_metadata(%{"title" => "Gred Glintstone - Videos", "channel" => "Gred Glintstone"})

      profile = media_profile_fixture(%{download_nfo: true})
      source = source_fixture(%{nfo_filepath: nil, media_profile_id: profile.id, collection_type: :channel})
      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.reload(source)

      assert File.read!(source.nfo_filepath) =~ "<title>Gred Glintstone</title>"

      File.rm!(source.nfo_filepath)
    end

    test "titles the NFO with a locked custom source name" do
      stub_series_metadata(%{"title" => "Gred Glintstone - Videos", "channel" => "Gred Glintstone"})

      profile = media_profile_fixture(%{download_nfo: true})

      source =
        source_fixture(%{
          nfo_filepath: nil,
          media_profile_id: profile.id,
          collection_type: :channel,
          custom_name: "Test",
          custom_name_locked: true
        })

      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.reload(source)

      assert source.custom_name == "Test"
      assert File.read!(source.nfo_filepath) =~ "<title>Test</title>"

      File.rm!(source.nfo_filepath)
    end

    test "does not store the NFO if not specified" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          filename = Path.join([Application.get_env(:pinchflat, :media_directory), "Season 1", "bar.mp4"])

          {:ok, source_details_return_fixture(%{filename: filename})}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, "{}"}
      end)

      profile = media_profile_fixture(%{download_nfo: false})
      source = source_fixture(%{nfo_filepath: nil, media_profile_id: profile.id})
      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.reload(source)

      refute source.nfo_filepath
    end

    test "does not store the NFO if the series directory cannot be determined" do
      stub(YtDlpRunnerMock, :run, fn
        _url, :get_source_details, _opts, _ot, _addl ->
          filename = Path.join([Application.get_env(:pinchflat, :media_directory), "foo", "bar.mp4"])

          {:ok, source_details_return_fixture(%{filename: filename})}

        _url, :get_source_metadata, _opts, _ot, _addl ->
          {:ok, "{}"}
      end)

      profile = media_profile_fixture(%{download_nfo: true})
      source = source_fixture(%{nfo_filepath: nil, media_profile_id: profile.id})
      perform_job(SourceMetadataStorageWorker, %{id: source.id})
      source = Repo.reload(source)

      refute source.nfo_filepath
    end
  end

  describe "perform/1 artwork repair mode and preservation" do
    test "backfilling a missing poster does not replace an existing channel fanart" do
      source = source_fixture(%{collection_type: :channel, custom_name_locked: true})
      source = Repo.preload(source, :metadata)
      folder = MetadataFileHelpers.metadata_directory_for(source)
      File.rm_rf!(folder)
      File.mkdir_p!(folder)
      fanart = Path.join(folder, "fanart.jpg")
      File.write!(fanart, "existing custom fanart")

      {:ok, source} =
        Sources.update_source(source, %{
          metadata: %{
            metadata_filepath: Path.join(folder, "source.json.gz"),
            fanart_filepath: fanart,
            poster_filepath: nil
          }
        })

      avatar = Path.join(Application.get_env(:pinchflat, :tmpfile_directory), "review146-avatar.jpg")
      banner = Path.join(Application.get_env(:pinchflat, :tmpfile_directory), "review146-banner.jpg")
      File.write!(avatar, "new avatar")
      File.write!(banner, "new banner")

      stub(YtDlpRunnerMock, :run, fn
        _, :get_source_details, _, _, _ ->
          {:ok, Jason.encode!(%{"_type" => "playlist", "id" => "123"})}

        _, :get_source_metadata, _, _, _ ->
          {:ok,
           Jason.encode!(%{
             "channel" => "Remote name",
             "description" => "Remote description",
             "thumbnails" => [
               %{"id" => "avatar_uncropped", "filepath" => avatar},
               %{"id" => "banner_uncropped", "filepath" => banner}
             ]
           })}
      end)

      assert :ok = perform_job(SourceMetadataStorageWorker, %{id: source.id})
      reloaded = Repo.preload(Repo.reload!(source), :metadata)
      assert File.read!(reloaded.metadata.poster_filepath) == "new avatar"
      assert File.read!(fanart) == "existing custom fanart"

      File.rm(avatar)
      File.rm(banner)
    end

    test "artwork_repair mode preserves custom_name, description, and NFO file" do
      source =
        source_fixture(%{
          collection_type: :channel,
          custom_name: "Original Preserved Name",
          custom_name_locked: true,
          description: "Original Preserved Description",
          description_locked: true
        })

      source = Repo.preload(source, :metadata)
      folder = MetadataFileHelpers.metadata_directory_for(source)
      File.rm_rf!(folder)
      File.mkdir_p!(folder)
      nfo_file = Path.join(folder, "tvshow.nfo")
      File.write!(nfo_file, "<tvshow><title>Original</title></tvshow>")

      {:ok, source} =
        Sources.update_source(source, %{
          nfo_filepath: nfo_file,
          metadata: %{
            metadata_filepath: Path.join(folder, "source.json.gz"),
            poster_filepath: nil
          }
        })

      avatar = Path.join(Application.get_env(:pinchflat, :tmpfile_directory), "repair-avatar.jpg")
      File.write!(avatar, "repaired poster")

      stub(YtDlpRunnerMock, :run, fn
        _, :get_source_metadata, _, _, _ ->
          {:ok,
           Jason.encode!(%{
             "channel" => "Overwritten Channel",
             "description" => "Overwritten Description",
             "thumbnails" => [
               %{"id" => "avatar_uncropped", "filepath" => avatar}
             ]
           })}
      end)

      assert :ok =
               perform_job(SourceMetadataStorageWorker, %{
                 "id" => source.id,
                 "mode" => "artwork_repair"
               })

      reloaded = Repo.preload(Repo.reload!(source), :metadata)
      assert reloaded.custom_name == "Original Preserved Name"
      assert reloaded.description == "Original Preserved Description"
      assert File.read!(nfo_file) == "<tvshow><title>Original</title></tvshow>"
      assert File.read!(reloaded.metadata.poster_filepath) == "repaired poster"

      File.rm(avatar)
    end
  end

  defp stub_series_metadata(metadata) do
    stub(YtDlpRunnerMock, :run, fn
      _url, :get_source_details, _opts, _ot, _addl ->
        filename = Path.join([Application.get_env(:pinchflat, :media_directory), "Season 1", "bar.mp4"])

        {:ok, source_details_return_fixture(%{filename: filename})}

      _url, :get_source_metadata, _opts, _ot, _addl ->
        {:ok, Phoenix.json_library().encode!(metadata)}
    end)
  end

  defp stub_metadata_refresh(metadata) do
    stub(YtDlpRunnerMock, :run, fn
      _url, :get_source_details, _opts, _ot, _addl ->
        {:ok, source_details_return_fixture()}

      _url, :get_source_metadata, _opts, _ot, _addl ->
        {:ok, Phoenix.json_library().encode!(metadata)}
    end)
  end
end
