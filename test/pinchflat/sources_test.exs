defmodule Pinchflat.SourcesTest do
  use Pinchflat.DataCase

  import ExUnit.CaptureLog
  import Pinchflat.TasksFixtures
  import Pinchflat.MediaFixtures
  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Sources
  alias Pinchflat.Sources.Source
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.Metadata.MetadataFileHelpers
  alias Pinchflat.Downloading.DownloadingHelpers
  alias Pinchflat.FastIndexing.FastIndexingWorker
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Metadata.SourceMetadataStorageWorker
  alias Pinchflat.SlowIndexing.MediaCollectionIndexingWorker

  @invalid_source_attrs %{name: nil, collection_id: nil}

  setup do
    original_level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Logger.configure(level: original_level)
    end)

    :ok
  end

  describe "schema" do
    test "defaults public media on and members-only media off" do
      source = %Source{}

      assert source.download_public_media
      refute source.download_members_only_media
    end

    test "source_metadata is deleted when the source is deleted" do
      source =
        source_fixture(%{metadata: %{metadata_filepath: "/metadata.json.gz"}})

      metadata = source.metadata
      assert {:ok, %Source{}} = Sources.delete_source(source)

      assert_raise Ecto.NoResultsError, fn ->
        Repo.reload!(metadata)
      end
    end

    test "can be JSON encoded without error" do
      source = source_fixture()

      assert {:ok, _} = Phoenix.json_library().encode(source)
    end
  end

  describe "SponsorBlock category overrides" do
    test "nil inherits the profile lists" do
      profile =
        media_profile_fixture(%{
          sponsorblock_remove_categories: ["sponsor"],
          sponsorblock_mark_categories: ["intro"]
        })

      source = source_fixture(%{media_profile_id: profile.id}) |> Repo.preload(:media_profile)

      assert Source.effective_sponsorblock_remove_categories(source) == ["sponsor"]
      assert Source.effective_sponsorblock_mark_categories(source) == ["intro"]
    end

    test "an empty list disables the action even when the profile enables it" do
      profile = media_profile_fixture(%{sponsorblock_remove_categories: ["sponsor"]})

      source =
        source_fixture(%{media_profile_id: profile.id, sponsorblock_remove_categories: []})
        |> Repo.preload(:media_profile)

      assert Source.effective_sponsorblock_remove_categories(source) == []
    end

    test "a non-empty list replaces the profile list" do
      profile = media_profile_fixture(%{sponsorblock_remove_categories: ["sponsor"]})

      source =
        source_fixture(%{media_profile_id: profile.id, sponsorblock_remove_categories: ["intro"]})
        |> Repo.preload(:media_profile)

      assert Source.effective_sponsorblock_remove_categories(source) == ["intro"]
    end

    test "an empty list is persisted as an empty list, not nil" do
      source = source_fixture(%{sponsorblock_mark_categories: []})
      reloaded = Repo.reload!(source)

      assert reloaded.sponsorblock_mark_categories == []
    end

    test "unknown categories are rejected" do
      source = source_fixture()

      changeset =
        Sources.change_source(source, %{sponsorblock_remove_categories: ["sponsor", "not_a_category"]})

      assert errors_on(changeset).sponsorblock_remove_categories != []
    end

    test "a category can't be both marked and removed" do
      source = source_fixture()

      changeset =
        Sources.change_source(source, %{
          sponsorblock_remove_categories: ["sponsor", "intro"],
          sponsorblock_mark_categories: ["intro"]
        })

      assert "can't mark and remove the same category: intro" in errors_on(changeset).sponsorblock_mark_categories
    end

    test "rejects a mark that overlaps the profile's remove list when remove is not overridden" do
      profile = media_profile_fixture(%{sponsorblock_remove_categories: ["sponsor"]})
      source = source_fixture(%{media_profile_id: profile.id}) |> Repo.preload(:media_profile)

      changeset = Sources.change_source(source, %{sponsorblock_mark_categories: ["sponsor"]})

      assert "can't mark and remove the same category: sponsor" in errors_on(changeset).sponsorblock_mark_categories
    end
  end

  describe "output_path_template/1" do
    test "returns the source's override if present" do
      source = source_fixture(%{output_path_template_override: "/override/{{ title }}.{{ ext }}"})

      assert Sources.output_path_template(source) == "/override/{{ title }}.{{ ext }}"
    end

    test "returns the media profile's template if no override is present" do
      media_profile = media_profile_fixture(%{output_path_template: "/profile/{{ title }}.{{ ext }}"})
      source = source_fixture(%{media_profile_id: media_profile.id})

      assert Sources.output_path_template(source) == "/profile/{{ title }}.{{ ext }}"
    end

    test "Treats empty strings as being blank" do
      media_profile = media_profile_fixture(%{output_path_template: "/profile/{{ title }}.{{ ext }}"})
      source = source_fixture(%{media_profile_id: media_profile.id, output_path_template_override: "  "})

      assert Sources.output_path_template(source) == "/profile/{{ title }}.{{ ext }}"
    end
  end

  describe "download_subdirectory validation" do
    test "normalizes slashes and trims surrounding separators" do
      changeset = Source.changeset(%Source{}, %{download_subdirectory: "\\Kids\\Bluey\\"}, :initial)

      assert Ecto.Changeset.get_field(changeset, :download_subdirectory) == "Kids/Bluey"
    end

    test "rejects drive-letter absolute paths" do
      changeset = Source.changeset(%Source{}, %{download_subdirectory: "C:/Kids/Bluey"}, :initial)

      assert "must be a relative path under the media root" in errors_on(changeset).download_subdirectory
    end

    test "rejects parent directory traversal" do
      changeset = Source.changeset(%Source{}, %{download_subdirectory: "../Kids"}, :initial)

      assert "cannot contain parent directory segments" in errors_on(changeset).download_subdirectory
    end
  end

  describe "use_cookies?/2" do
    test "returns true if the source has been set to use cookies" do
      source = source_fixture(%{cookie_behaviour: :all_operations})
      assert Sources.use_cookies?(source, :downloading)
    end

    test "returns false if the source has not been set to use cookies" do
      source = source_fixture(%{cookie_behaviour: :disabled})
      refute Sources.use_cookies?(source, :downloading)
    end

    test "returns true if the action is indexing and the source is set to :when_needed" do
      source = source_fixture(%{cookie_behaviour: :when_needed})
      assert Sources.use_cookies?(source, :indexing)
    end

    test "returns false if the action is downloading and the source is set to :when_needed" do
      source = source_fixture(%{cookie_behaviour: :when_needed})
      refute Sources.use_cookies?(source, :downloading)
    end

    test "returns true if the action is error_recovery and the source is set to :when_needed" do
      source = source_fixture(%{cookie_behaviour: :when_needed})
      assert Sources.use_cookies?(source, :error_recovery)
    end
  end

  describe "player client validation" do
    test "defaults to yt-dlp's player-client selection" do
      changeset = Source.changeset(%Source{}, %{}, :initial)

      assert Ecto.Changeset.get_field(changeset, :player_client) == nil
      refute Map.has_key?(errors_on(changeset), :player_client)
    end

    test "requires account cookies for the web creator client" do
      changeset =
        Source.changeset(
          %Source{},
          %{player_client: :web_creator, cookie_behaviour: :disabled},
          :initial
        )

      assert "requires account cookies; select When Needed or All Operations" in errors_on(changeset).player_client
    end

    test "rejects cookie-incompatible clients when cookies are enabled" do
      changeset =
        Source.changeset(
          %Source{},
          %{player_client: :android, cookie_behaviour: :all_operations},
          :initial
        )

      assert "does not support account cookies; set Cookie Behaviour to Disabled" in errors_on(changeset).player_client
    end

    test "allows android when cookies are disabled" do
      changeset =
        Source.changeset(
          %Source{},
          %{player_client: :android, cookie_behaviour: :disabled},
          :initial
        )

      refute Map.has_key?(errors_on(changeset), :player_client)
    end
  end

  describe "cookie file helpers" do
    setup do
      extras_directory =
        Path.join(System.tmp_dir!(), "pinchflat-source-cookie-tests-#{System.unique_integer([:positive])}")

      original_directory = Application.get_env(:pinchflat, :extras_directory)

      Application.put_env(:pinchflat, :extras_directory, extras_directory)
      File.mkdir_p!(extras_directory)

      on_exit(fn ->
        Application.put_env(:pinchflat, :extras_directory, original_directory)
        File.rm_rf!(extras_directory)
      end)

      %{extras_directory: extras_directory}
    end

    test "write_cookie_file/1 creates the cookie file and stores the contents", %{extras_directory: extras_directory} do
      assert :ok =
               Sources.write_cookie_file("# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tNAME\tvalue\n")

      assert File.read!(Path.join(extras_directory, "cookies.txt")) ==
               "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tNAME\tvalue\n"
    end

    test "cookie_file_configured?/0 returns true only when the cookie file has content" do
      refute Sources.cookie_file_configured?()

      assert :ok =
               Sources.write_cookie_file("# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tNAME\tvalue\n")

      assert Sources.cookie_file_configured?()
    end

    test "read_cookie_file/0 returns the current cookie file contents" do
      assert :ok =
               Sources.write_cookie_file("# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tNAME\tvalue\n")

      assert {:ok, "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tNAME\tvalue\n"} =
               Sources.read_cookie_file()
    end
  end

  describe "list_sources/0" do
    test "it returns all sources" do
      source = source_fixture()
      assert Sources.list_sources() == [source]
    end
  end

  describe "list_sources_for/1" do
    test "returns all sources for a given media profile" do
      media_profile = media_profile_fixture()
      source = source_fixture(media_profile_id: media_profile.id)

      assert Sources.list_sources_for(media_profile) == [source]
    end
  end

  describe "get_source!/1" do
    test "it returns the source with given id" do
      source = source_fixture()
      assert Sources.get_source!(source.id) == source
    end
  end

  describe "enrich_new_source_attrs_from_url/2" do
    test "adds a suggested name and detected source type for a channel" do
      url = "https://www.youtube.com/@enriched"

      expect(YtDlpRunnerMock, :run, fn ^url, :get_source_details, _opts, _ot, _addl ->
        {:ok,
         Phoenix.json_library().encode!(%{
           channel: "Enriched Channel",
           channel_id: "UCenriched",
           playlist_id: "UCenriched",
           playlist_title: "Enriched Channel"
         })}
      end)

      assert %{"custom_name" => "Enriched Channel", "source_type" => :channel, "original_url" => ^url} =
               Sources.enrich_new_source_attrs_from_url(%{"original_url" => url})
    end

    test "formats playlist names with channel and title" do
      url = "https://www.youtube.com/playlist?list=PLxyz"

      expect(YtDlpRunnerMock, :run, fn ^url, :get_source_details, _opts, _ot, _addl ->
        {:ok,
         Phoenix.json_library().encode!(%{
           channel: "Owner",
           channel_id: "UCowner",
           playlist_id: "PLxyz",
           playlist_title: "My Playlist"
         })}
      end)

      assert %{"custom_name" => "Owner | My Playlist", "source_type" => :playlist} =
               Sources.enrich_new_source_attrs_from_url(%{"original_url" => url})
    end

    test "leaves attrs unchanged when custom_name and source type are explicit" do
      attrs = %{
        "original_url" => "https://www.youtube.com/playlist?list=PLxyz",
        "custom_name" => "My Label",
        "source_type" => :playlist
      }

      assert attrs == Sources.enrich_new_source_attrs_from_url(attrs)
    end
  end

  describe "create_source/2" do
    test "automatically sets the UUID" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123"
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)
      assert String.length(source.uuid) == 36
    end

    test "UUID is not writable by the user" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        uuid: "some_uuid"
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)
      assert String.length(source.uuid) == 36
    end

    test "creates a source and adds name + ID from runner response for channels" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123"
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)
      assert source.collection_name == "some channel name"
      assert String.starts_with?(source.collection_id, "some_channel_id_")
    end

    test "logs structured source creation details" do
      expect(YtDlpRunnerMock, :run, &playlist_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/playlist?list=abc123"
      }

      log =
        capture_log([level: :info], fn ->
          assert {:ok, %Source{}} = Sources.create_source(valid_attrs, run_post_commit_tasks: false)
        end)

      assert log =~ "source_created"
      assert log =~ "collection_type=playlist"
      assert log =~ "selection_mode=all"
      assert log =~ "download_media=true"
      assert log =~ "enabled=true"
    end

    test "creates a source and adds name + ID for playlists" do
      expect(YtDlpRunnerMock, :run, &playlist_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/playlist?list=abc123"
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)
      assert source.collection_name == "some playlist name"
      assert String.starts_with?(source.collection_id, "some_playlist_id_")
    end

    test "stores the playlist owner as the source owner_channel_id" do
      owner_channel_id = "UC" <> String.duplicate("a", 22)

      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl ->
        Phoenix.json_library().encode(%{
          channel: "Uploader of the first item",
          channel_id: "UC" <> String.duplicate("b", 22),
          playlist_id: "PLabc123",
          playlist_title: "Some playlist",
          playlist_channel: "Playlist owner",
          playlist_channel_id: owner_channel_id
        })
      end)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/playlist?list=PLabc123"
      }

      assert {:ok, %Source{collection_type: :playlist} = source} =
               Sources.create_source(valid_attrs, run_post_commit_tasks: false)

      assert source.owner_channel_id == owner_channel_id
    end

    test "stores the channel ID as the source owner_channel_id for channels" do
      channel_id = "UC" <> String.duplicate("c", 22)

      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl ->
        Phoenix.json_library().encode(%{
          channel: "Channel owner",
          channel_id: channel_id,
          playlist_id: channel_id,
          playlist_title: "Channel owner - Videos"
        })
      end)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/#{channel_id}"
      }

      assert {:ok, %Source{collection_type: :channel} = source} =
               Sources.create_source(valid_attrs, run_post_commit_tasks: false)

      assert source.owner_channel_id == channel_id
    end

    test "creates a source and adds name + ID for single videos" do
      expect(YtDlpRunnerMock, :run, &video_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/watch?v=72maj9FLQZI",
        fast_index: true,
        index_frequency_minutes: 123
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)
      assert source.collection_type == :video
      assert source.collection_name == "some one-off video"
      assert source.collection_id == "72maj9FLQZI"
      refute source.fast_index
      assert source.index_frequency_minutes == 0
    end

    for source_type <- [:automatic, :channel],
        url <- [
          "https://www.youtube.com/@noiraeris/videos",
          "https://www.youtube.com/channel/UC45YSEzxig0MHVOn1bR13ww"
        ] do
      test "creates a channel from collection metadata with #{source_type} selected for #{url}" do
        expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl ->
          Phoenix.json_library().encode(%{
            playlist_channel: "Channel owner",
            playlist_channel_id: "UCowner",
            playlist_id: "UCowner",
            playlist_title: "Channel owner - Videos"
          })
        end)

        attrs = %{
          media_profile_id: media_profile_fixture().id,
          original_url: unquote(url),
          source_type: unquote(source_type)
        }

        assert {:ok, %Source{collection_type: :channel, collection_id: "UCowner", collection_name: "Channel owner"}} =
                 Sources.create_source(attrs, run_post_commit_tasks: false)
      end
    end

    test "creates a source when the explicit channel type matches inspected metadata" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        source_type: :channel
      }

      assert {:ok, %Source{collection_type: :channel}} =
               Sources.create_source(attrs, run_post_commit_tasks: false)
    end

    test "creates a source when the explicit playlist type matches inspected metadata" do
      expect(YtDlpRunnerMock, :run, &playlist_mock/5)

      attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/playlist?list=abc123",
        source_type: :playlist
      }

      assert {:ok, %Source{collection_type: :playlist}} =
               Sources.create_source(attrs, run_post_commit_tasks: false)
    end

    test "creates a source when the explicit video type matches inspected metadata" do
      expect(YtDlpRunnerMock, :run, &video_mock/5)

      attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/watch?v=72maj9FLQZI",
        source_type: :video
      }

      assert {:ok, %Source{collection_type: :video}} =
               Sources.create_source(attrs, run_post_commit_tasks: false)
    end

    test "rejects an explicit type when inspected metadata resolves to another type" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        source_type: :playlist
      }

      assert {:error, %Ecto.Changeset{} = changeset} =
               Sources.create_source(attrs, run_post_commit_tasks: false)

      assert errors_on(changeset).original_url == [
               "the selected source type is Playlist, but this URL resolves to a Channel; choose Channel or Automatic"
             ]
    end

    test "rejects an explicit video type for an obvious channel URL without inspection" do
      attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        source_type: :video
      }

      assert {:error, %Ecto.Changeset{} = changeset} =
               Sources.create_source(attrs, run_post_commit_tasks: false)

      assert errors_on(changeset).original_url == [
               "could not inspect this URL as a Video; check the URL or choose Automatic"
             ]
    end

    test "adds an error if the runner fails" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl -> {:error, "some error", 1} end)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123"
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Sources.create_source(valid_attrs)
      assert "could not fetch source details from URL" in errors_on(changeset).original_url
    end

    test "adds an error if the runner succeeds but the result was invalid JSON" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, _addl -> {:ok, "Not JSON"} end)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123"
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Sources.create_source(valid_attrs)
      assert "could not fetch source details from URL" in errors_on(changeset).original_url
    end

    test "you can specify a custom custom_name" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        custom_name: "some custom name"
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)

      assert source.custom_name == "some custom name"
    end

    test "friendly name is pulled from collection_name if not specified" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123"
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)

      assert source.custom_name == "some channel name"
    end

    test "creation enforces uniqueness of collection_id scoped to the media_profile and title regex" do
      expect(YtDlpRunnerMock, :run, 2, fn _url, :get_source_details, _opts, _ot, _addl ->
        {:ok,
         Phoenix.json_library().encode!(%{
           channel: "some channel name",
           channel_id: "some_channel_id_12345678",
           playlist_id: "some_channel_id_12345678",
           playlist_title: "some channel name - videos"
         })}
      end)

      valid_once_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        title_filter_regex: nil
      }

      assert {:ok, %Source{}} = Sources.create_source(valid_once_attrs)
      assert {:error, %Ecto.Changeset{}} = Sources.create_source(valid_once_attrs)
    end

    test "creation lets you duplicate collection_ids and profiles as long as the regex is different" do
      expect(YtDlpRunnerMock, :run, 2, fn _url, :get_source_details, _opts, _ot, _addl ->
        {:ok,
         Phoenix.json_library().encode!(%{
           channel: "some channel name",
           channel_id: "some_channel_id_12345678",
           playlist_id: "some_channel_id_12345678",
           playlist_title: "some channel name - videos"
         })}
      end)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        name: "some name",
        original_url: "https://www.youtube.com/channel/abc123"
      }

      source_1_attrs = Map.merge(valid_attrs, %{title_filter_regex: "foo"})
      source_2_attrs = Map.merge(valid_attrs, %{title_filter_regex: "bar"})

      assert {:ok, %Source{}} = Sources.create_source(source_1_attrs)
      assert {:ok, %Source{}} = Sources.create_source(source_2_attrs)
    end

    test "creation lets you duplicate collection_ids as long as the media profile is different" do
      expect(YtDlpRunnerMock, :run, 2, fn _url, :get_source_details, _opts, _ot, _addl ->
        {:ok,
         Phoenix.json_library().encode!(%{
           channel: "some channel name",
           channel_id: "some_channel_id_12345678",
           playlist_id: "some_channel_id_12345678",
           playlist_title: "some channel name - videos"
         })}
      end)

      valid_attrs = %{
        name: "some name",
        original_url: "https://www.youtube.com/channel/abc123",
        title_filter_regex: "TEST"
      }

      source_1_attrs = Map.merge(valid_attrs, %{media_profile_id: media_profile_fixture().id})
      source_2_attrs = Map.merge(valid_attrs, %{media_profile_id: media_profile_fixture().id})

      assert {:ok, %Source{}} = Sources.create_source(source_1_attrs)
      assert {:ok, %Source{}} = Sources.create_source(source_2_attrs)
    end

    test "collection_type is inferred from source details" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)
      expect(YtDlpRunnerMock, :run, &playlist_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123"
      }

      assert {:ok, %Source{} = source_1} = Sources.create_source(valid_attrs)
      assert {:ok, %Source{} = source_2} = Sources.create_source(valid_attrs)

      assert source_1.collection_type == :channel
      assert source_2.collection_type == :playlist
    end

    test "creation with invalid data returns error changeset" do
      assert {:error, %Ecto.Changeset{}} = Sources.create_source(@invalid_source_attrs)
    end

    test "creation with invalid data fails fast and does not call the runner" do
      expect(YtDlpRunnerMock, :run, 0, &channel_mock/5)

      assert {:error, %Ecto.Changeset{}} = Sources.create_source(@invalid_source_attrs)
    end

    test "creation will schedule the indexing task" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123"
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)

      assert_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})
    end

    test "creation will schedule a fast indexing job if the fast_index option is set" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        fast_index: true
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)

      assert_enqueued(worker: FastIndexingWorker, args: %{"id" => source.id})
    end

    test "creation will not schedule a fast indexing job if the fast_index option is not set" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        fast_index: false
      }

      assert {:ok, %Source{}} = Sources.create_source(valid_attrs)

      refute_enqueued(worker: FastIndexingWorker)
    end

    test "creation will not schedule a fast indexing job for single video sources" do
      expect(YtDlpRunnerMock, :run, &video_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/watch?v=72maj9FLQZI",
        fast_index: true
      }

      assert {:ok, %Source{}} = Sources.create_source(valid_attrs)

      refute_enqueued(worker: FastIndexingWorker)
    end

    test "creation schedules an index test even if the index frequency is 0" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        index_frequency_minutes: 0
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)

      assert_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})
    end

    test "fast indexing preserves the requested full-index interval" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        fast_index: true,
        index_frequency_minutes: 360
      }

      assert {:ok, %Source{index_frequency_minutes: 360} = source} = Sources.create_source(valid_attrs)
      assert_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})
      assert_enqueued(worker: FastIndexingWorker, args: %{"id" => source.id})
    end

    test "disabling fast index will not change the index frequency" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        fast_index: false,
        index_frequency_minutes: 0
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)

      assert source.index_frequency_minutes == 0
    end

    test "creating will kickoff a metadata storage worker" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        fast_index: false,
        index_frequency_minutes: 0
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)

      assert_enqueued(worker: SourceMetadataStorageWorker, args: %{"id" => source.id})
    end

    test "delay_automatic_download puts playlists into manual selection mode" do
      expect(YtDlpRunnerMock, :run, &playlist_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/playlist?list=abc123"
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs, delay_automatic_download: true)
      assert source.collection_type == :playlist
      assert source.selection_mode == :manual
      refute source.download_media
    end

    test "delay_automatic_download does not change channel behavior" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123"
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs, delay_automatic_download: true)
      assert source.collection_type == :channel
      assert source.selection_mode == :all
      assert source.download_media
    end

    test "playlist creation without delay_automatic_download keeps automatic downloads enabled" do
      expect(YtDlpRunnerMock, :run, &playlist_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/playlist?list=abc123"
      }

      assert {:ok, %Source{} = source} = Sources.create_source(valid_attrs)
      assert source.collection_type == :playlist
      assert source.selection_mode == :all
      assert source.download_media
    end
  end

  describe "create_source/2 when testing yt-dlp options" do
    test "sets use_cookies to true if the source has been set to use cookies" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, addl ->
        assert Keyword.get(addl, :use_cookies)

        {:ok, playlist_return()}
      end)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        cookie_behaviour: :all_operations
      }

      assert {:ok, %Source{}} = Sources.create_source(valid_attrs)
    end

    test "does not set use_cookies if the source uses cookies when needed" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, addl ->
        refute Keyword.get(addl, :use_cookies)

        {:ok, playlist_return()}
      end)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        cookie_behaviour: :when_needed
      }

      assert {:ok, %Source{}} = Sources.create_source(valid_attrs)
    end

    test "does not set use_cookies if the source has not been set to use cookies" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, addl ->
        refute Keyword.get(addl, :use_cookies)

        {:ok, playlist_return()}
      end)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        cookie_behaviour: :disabled
      }

      assert {:ok, %Source{}} = Sources.create_source(valid_attrs)
    end

    test "skips sleep interval" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, _opts, _ot, addl ->
        assert Keyword.get(addl, :skip_sleep_interval)

        {:ok, playlist_return()}
      end)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123"
      }

      assert {:ok, %Source{}} = Sources.create_source(valid_attrs)
    end

    test "passes a source player-client override to source details" do
      expect(YtDlpRunnerMock, :run, fn _url, :get_source_details, opts, _ot, _addl ->
        assert {:extractor_args, "youtube:player-client=android"} in opts

        {:ok, playlist_return()}
      end)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123",
        player_client: :android
      }

      assert {:ok, %Source{player_client: :android}} = Sources.create_source(valid_attrs)
    end
  end

  describe "create_source/2 when testing its options" do
    test "run_post_commit_tasks: false won't enqueue post-commit tasks" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      valid_attrs = %{
        media_profile_id: media_profile_fixture().id,
        original_url: "https://www.youtube.com/channel/abc123"
      }

      assert {:ok, %Source{}} = Sources.create_source(valid_attrs, run_post_commit_tasks: false)

      refute_enqueued(worker: MediaCollectionIndexingWorker)
      refute_enqueued(worker: SourceMetadataStorageWorker)
    end
  end

  describe "update_source/3" do
    test "updates with valid data updates the source" do
      source = source_fixture()
      update_attrs = %{collection_name: "some updated name"}

      assert {:ok, %Source{} = source} = Sources.update_source(source, update_attrs)
      assert source.collection_name == "some updated name"
    end

    test "moves existing source files when the download subdirectory changes" do
      media_root = Application.get_env(:pinchflat, :media_directory)
      old_subdirectory = Path.join(["TV Shows", "Old Source #{System.unique_integer([:positive])}"])
      new_subdirectory = Path.join(["TV Shows", "New Source #{System.unique_integer([:positive])}"])
      old_directory = Path.join(media_root, old_subdirectory)
      new_directory = Path.join(media_root, new_subdirectory)

      old_nfo_filepath = Path.join(old_directory, "tvshow.nfo")
      old_poster_filepath = Path.join(old_directory, "poster.jpg")
      old_media_filepath = Path.join([old_directory, "Season 1", "episode.mkv"])
      old_thumbnail_filepath = Path.join([old_directory, "Season 1", "episode-thumb.jpg"])
      old_subtitle_filepath = Path.join([old_directory, "Season 1", "episode.en.srt"])

      File.mkdir_p!(Path.join(new_directory, "Season 1"))
      FilesystemUtils.write_p!(old_nfo_filepath, "source nfo")
      FilesystemUtils.write_p!(old_poster_filepath, "poster")
      FilesystemUtils.write_p!(old_media_filepath, "media")
      FilesystemUtils.write_p!(old_thumbnail_filepath, "thumb")
      FilesystemUtils.write_p!(old_subtitle_filepath, "subtitle")

      source =
        source_fixture(%{
          download_subdirectory: old_subdirectory,
          series_directory: old_directory,
          nfo_filepath: old_nfo_filepath,
          poster_filepath: old_poster_filepath
        })

      media_item =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: old_media_filepath,
          thumbnail_filepath: old_thumbnail_filepath,
          subtitle_filepaths: [["en", old_subtitle_filepath]]
        })

      assert {:ok, %Source{} = source} = Sources.update_source(source, %{download_subdirectory: new_subdirectory})

      new_nfo_filepath = Path.join(new_directory, "tvshow.nfo")
      new_poster_filepath = Path.join(new_directory, "poster.jpg")
      new_media_filepath = Path.join([new_directory, "Season 1", "episode.mkv"])
      new_thumbnail_filepath = Path.join([new_directory, "Season 1", "episode-thumb.jpg"])
      new_subtitle_filepath = Path.join([new_directory, "Season 1", "episode.en.srt"])

      assert source.series_directory == new_directory
      assert source.nfo_filepath == new_nfo_filepath
      assert source.poster_filepath == new_poster_filepath
      assert File.exists?(new_nfo_filepath)
      assert File.exists?(new_poster_filepath)
      assert File.exists?(new_media_filepath)
      assert File.exists?(new_thumbnail_filepath)
      assert File.exists?(new_subtitle_filepath)
      refute File.exists?(old_directory)

      media_item = Repo.reload!(media_item)
      assert media_item.media_filepath == new_media_filepath
      assert media_item.thumbnail_filepath == new_thumbnail_filepath
      assert media_item.subtitle_filepaths == [["en", new_subtitle_filepath]]
    end

    test "updates with invalid data fails fast and does not call the runner" do
      expect(YtDlpRunnerMock, :run, 0, &channel_mock/5)

      source = source_fixture()

      assert {:error, %Ecto.Changeset{}} = Sources.update_source(source, @invalid_source_attrs)
    end

    test "updating the original_url will re-fetch the source details for channels" do
      expect(YtDlpRunnerMock, :run, &channel_mock/5)

      source = source_fixture()
      update_attrs = %{original_url: "https://www.youtube.com/channel/abc123"}

      assert {:ok, %Source{} = source} = Sources.update_source(source, update_attrs)
      assert source.collection_name == "some channel name"
      assert String.starts_with?(source.collection_id, "some_channel_id_")
    end

    test "updating the original_url will re-fetch the source details for playlists" do
      expect(YtDlpRunnerMock, :run, &playlist_mock/5)

      source = source_fixture()
      update_attrs = %{original_url: "https://www.youtube.com/playlist?list=abc123"}

      assert {:ok, %Source{} = source} = Sources.update_source(source, update_attrs)
      assert source.collection_name == "some playlist name"
      assert String.starts_with?(source.collection_id, "some_playlist_id_")
    end

    test "not updating the original_url will not re-fetch the source details" do
      expect(YtDlpRunnerMock, :run, 0, &channel_mock/5)

      source = source_fixture()
      update_attrs = %{name: "some updated name"}

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
    end

    test "updates with invalid data returns error changeset" do
      source = source_fixture()

      assert {:error, %Ecto.Changeset{}} =
               Sources.update_source(source, @invalid_source_attrs)

      assert source == Sources.get_source!(source.id)
    end

    test "updating will kickoff a metadata storage worker if the original_url changes" do
      expect(YtDlpRunnerMock, :run, &playlist_mock/5)
      source = source_fixture()
      update_attrs = %{original_url: "https://www.youtube.com/channel/cba321"}

      assert {:ok, %Source{} = source} = Sources.update_source(source, update_attrs)

      assert_enqueued(worker: SourceMetadataStorageWorker, args: %{"id" => source.id})
    end

    test "updating will not kickoff a metadata storage worker other attrs change" do
      source = source_fixture()
      update_attrs = %{name: "some new name"}

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)

      refute_enqueued(worker: SourceMetadataStorageWorker)
    end

    test "updating will kickoff a metadata storage worker if the media_profile_id changes" do
      source = source_fixture()
      new_profile = media_profile_fixture()
      update_attrs = %{media_profile_id: new_profile.id}

      assert {:ok, %Source{} = source} = Sources.update_source(source, update_attrs)

      assert_enqueued(worker: SourceMetadataStorageWorker, args: %{"id" => source.id})
    end
  end

  describe "update_source/3 when testing media download tasks" do
    test "enabling the download_media attribute will schedule a download task" do
      source = source_fixture(download_media: false)
      media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      update_attrs = %{download_media: true}

      refute_enqueued(worker: MediaDownloadWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => media_item.id})
    end

    test "disabling the download_media attribute will cancel the download task" do
      source = source_fixture(download_media: true, enabled: true)
      media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      update_attrs = %{download_media: false}
      DownloadingHelpers.enqueue_pending_download_tasks(source)

      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => media_item.id})
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: MediaDownloadWorker)
    end

    test "enabling download_media will not schedule a task if the source is disabled" do
      source = source_fixture(download_media: false, enabled: false)
      _media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      update_attrs = %{download_media: true}

      refute_enqueued(worker: MediaDownloadWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: MediaDownloadWorker)
    end

    test "disabling a source will cancel any pending download tasks" do
      source = source_fixture(download_media: true, enabled: true)
      media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      update_attrs = %{enabled: false}
      DownloadingHelpers.enqueue_pending_download_tasks(source)

      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => media_item.id})
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: MediaDownloadWorker)
    end

    test "enabling a source will schedule a download task if download_media is true" do
      source = source_fixture(download_media: true, enabled: false)
      media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      update_attrs = %{enabled: true}

      refute_enqueued(worker: MediaDownloadWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => media_item.id})
    end

    test "enabling a source will not schedule a download task if download_media is false" do
      source = source_fixture(download_media: false, enabled: false)
      _media_item = media_item_fixture(source_id: source.id, media_filepath: nil)
      update_attrs = %{enabled: true}

      refute_enqueued(worker: MediaDownloadWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: MediaDownloadWorker)
    end
  end

  describe "update_source/3 when testing slow indexing" do
    test "updating the index frequency to >0 will re-schedule the indexing task" do
      source = source_fixture()
      update_attrs = %{index_frequency_minutes: 123}

      assert {:ok, %Source{} = source} = Sources.update_source(source, update_attrs)
      assert source.index_frequency_minutes == 123
      assert_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})
    end

    test "updating the index frequency to 0 will not re-schedule the indexing task" do
      source = source_fixture()
      update_attrs = %{index_frequency_minutes: 0}

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)

      refute_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})
    end

    test "updating the index frequency to 0 will delete any pending tasks" do
      source = source_fixture()
      update_attrs = %{index_frequency_minutes: 0}

      {:ok, job_1} = Oban.insert(FastIndexingWorker.new(%{"id" => source.id}))
      task_1 = task_fixture(source_id: source.id, job_id: job_1.id)
      {:ok, job_2} = Oban.insert(MediaCollectionIndexingWorker.new(%{"id" => source.id}))
      task_2 = task_fixture(source_id: source.id, job_id: job_2.id)

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)

      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(task_1) end
      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(task_2) end
    end

    test "not updating the index frequency will not re-schedule the indexing task or delete tasks" do
      source = source_fixture()
      task = task_fixture(source_id: source.id)
      update_attrs = %{name: "some updated name"}

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)

      assert Repo.reload!(task)
      refute_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})
    end

    test "disabling a source will delete any pending tasks" do
      source = source_fixture()
      update_attrs = %{enabled: false}

      {:ok, job} = Oban.insert(MediaCollectionIndexingWorker.new(%{"id" => source.id}))
      task = task_fixture(source_id: source.id, job_id: job.id)

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)

      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(task) end
    end

    test "updating the index frequency will not create a task if the source is disabled" do
      source = source_fixture(enabled: false)
      update_attrs = %{index_frequency_minutes: 123}

      refute_enqueued(worker: MediaCollectionIndexingWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: MediaCollectionIndexingWorker)
    end

    test "enabling a source will create a task if the index frequency is >0" do
      source = source_fixture(enabled: false, index_frequency_minutes: 123)
      update_attrs = %{enabled: true}

      refute_enqueued(worker: MediaCollectionIndexingWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      assert_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})
    end

    test "enabling a source will not create a task if the index frequency is 0" do
      source = source_fixture(enabled: false, index_frequency_minutes: 0)
      update_attrs = %{enabled: true}

      refute_enqueued(worker: MediaCollectionIndexingWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: MediaCollectionIndexingWorker)
    end

    test "widening the index cutoff further into the past forces a re-index" do
      source = source_fixture(index_cutoff_date: ~D[2026-06-01])
      update_attrs = %{index_cutoff_date: ~D[2026-01-01]}

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      assert_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id, "force" => true})
    end

    test "removing the index cutoff entirely forces a re-index" do
      source = source_fixture(index_cutoff_date: ~D[2026-06-01])
      update_attrs = %{index_cutoff_date: nil}

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      assert_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id, "force" => true})
    end

    test "narrowing the index cutoff closer to the present will not re-index" do
      source = source_fixture(index_cutoff_date: ~D[2026-01-01])
      update_attrs = %{index_cutoff_date: ~D[2026-06-01]}

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: MediaCollectionIndexingWorker)
    end

    test "adding a cutoff to a previously unbounded source will not re-index" do
      source = source_fixture(index_cutoff_date: nil)
      update_attrs = %{index_cutoff_date: ~D[2026-06-01]}

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: MediaCollectionIndexingWorker)
    end

    test "widening the index cutoff will not re-index a disabled source" do
      source = source_fixture(enabled: false, index_cutoff_date: ~D[2026-06-01])
      update_attrs = %{index_cutoff_date: ~D[2026-01-01]}

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: MediaCollectionIndexingWorker)
    end
  end

  describe "update_source/3 when testing fast indexing" do
    test "enabling fast_index will schedule a fast indexing task" do
      source = source_fixture(fast_index: false)
      update_attrs = %{fast_index: true}

      refute_enqueued(worker: FastIndexingWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      assert_enqueued(worker: FastIndexingWorker, args: %{"id" => source.id})
    end

    test "disabling fast_index will cancel the fast indexing task" do
      source = source_fixture(fast_index: true)
      update_attrs = %{fast_index: false}
      {:ok, job} = Oban.insert(FastIndexingWorker.new(%{"id" => source.id}))
      task_fixture(source_id: source.id, job_id: job.id)

      assert_enqueued(worker: FastIndexingWorker, args: %{"id" => source.id})
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: FastIndexingWorker)
    end

    test "fast indexing preserves the requested full-index interval" do
      source = source_fixture(%{fast_index: true, index_frequency_minutes: 43_200})
      {:ok, fast_job} = Oban.insert(FastIndexingWorker.new(%{"id" => source.id}))
      task_fixture(source_id: source.id, job_id: fast_job.id)
      {:ok, full_job} = Oban.insert(MediaCollectionIndexingWorker.new(%{"id" => source.id}))
      task_fixture(source_id: source.id, job_id: full_job.id)

      assert {:ok, %{index_frequency_minutes: 360, fast_index: true}} =
               Sources.update_source(source, %{index_frequency_minutes: 360})

      assert Oban.Job |> Repo.get!(fast_job.id) |> Map.fetch!(:state) == "available"
      assert [replacement] = all_enqueued(worker: MediaCollectionIndexingWorker, args: %{"id" => source.id})
      assert replacement.id != full_job.id
    end

    test "disabling fast index will not change the index frequency" do
      source = source_fixture(%{fast_index: false})
      update_attrs = %{index_frequency_minutes: 0}

      assert {:ok, source} = Sources.update_source(source, update_attrs)

      assert source.index_frequency_minutes == 0
    end

    test "disabling a source will delete any pending tasks" do
      source = source_fixture()
      update_attrs = %{enabled: false}

      {:ok, job} = Oban.insert(FastIndexingWorker.new(%{"id" => source.id}))
      task = task_fixture(source_id: source.id, job_id: job.id)

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)

      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(task) end
    end

    test "updating fast indexing will not create a task if the source is disabled" do
      source = source_fixture(enabled: false, fast_index: false)
      update_attrs = %{fast_index: true}

      refute_enqueued(worker: FastIndexingWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: FastIndexingWorker)
    end

    test "enabling a source will create a task if fast_index is true" do
      source = source_fixture(enabled: false, fast_index: true)
      update_attrs = %{enabled: true}

      refute_enqueued(worker: FastIndexingWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      assert_enqueued(worker: FastIndexingWorker, args: %{"id" => source.id})
    end

    test "enabling a source will not create a task if fast_index is false" do
      source = source_fixture(enabled: false, fast_index: false)
      update_attrs = %{enabled: true}

      refute_enqueued(worker: FastIndexingWorker)
      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs)
      refute_enqueued(worker: FastIndexingWorker)
    end
  end

  describe "update_source/3 when testing options" do
    test "run_post_commit_tasks: false won't enqueue post-commit tasks" do
      source = source_fixture(%{fast_index: false, download_media: false, index_frequency_minutes: -1})
      update_attrs = %{fast_index: true, download_media: true, index_frequency_minutes: 100}

      assert {:ok, %Source{}} = Sources.update_source(source, update_attrs, run_post_commit_tasks: false)

      refute_enqueued(worker: MediaCollectionIndexingWorker)
      refute_enqueued(worker: SourceMetadataStorageWorker)
      refute_enqueued(worker: MediaDownloadWorker)
      refute_enqueued(worker: FastIndexingWorker)
    end
  end

  describe "apply_media_selection/3" do
    test "saves selection state without enabling downloads" do
      source = source_fixture(%{collection_type: :playlist, selection_mode: :manual, download_media: false})
      selected = media_item_fixture(%{source_id: source.id, media_filepath: nil, prevent_download: true})
      unselected = media_item_fixture(%{source_id: source.id, media_filepath: nil, prevent_download: false})

      assert {:ok, %Source{} = updated_source} = Sources.apply_media_selection(source, [selected.id])

      refute updated_source.download_media
      refute Repo.reload!(selected).prevent_download
      assert Repo.reload!(unselected).prevent_download
      assert Repo.reload!(selected).download_prevented_reason == nil
      assert Repo.reload!(unselected).download_prevented_reason == :manual
      refute_enqueued(worker: MediaDownloadWorker)
    end

    test "enables downloads and enqueues only selected pending items" do
      source = source_fixture(%{collection_type: :playlist, selection_mode: :manual, download_media: false})
      selected = media_item_fixture(%{source_id: source.id, media_filepath: nil, prevent_download: true})
      _unselected = media_item_fixture(%{source_id: source.id, media_filepath: nil, prevent_download: false})

      _downloaded =
        media_item_fixture(%{
          source_id: source.id,
          media_filepath: "/tmp/already-downloaded.mp4",
          prevent_download: true
        })

      assert {:ok, %Source{} = updated_source} =
               Sources.apply_media_selection(source, [selected.id], enable_downloads: true)

      assert updated_source.download_media
      assert [%{args: %{"id" => selected_id}}] = all_enqueued(worker: MediaDownloadWorker)
      assert selected_id == selected.id
    end
  end

  describe "restore_automatic_downloads/1" do
    test "switches a manual playlist back to automatic downloads and clears prevented media" do
      source = source_fixture(%{collection_type: :playlist, selection_mode: :manual, download_media: false})
      first = media_item_fixture(%{source_id: source.id, media_filepath: nil, prevent_download: true})
      second = media_item_fixture(%{source_id: source.id, media_filepath: nil, prevent_download: true})

      assert {:ok, %Source{} = restored_source} = Sources.restore_automatic_downloads(source)

      assert restored_source.selection_mode == :all
      assert restored_source.download_media
      refute Repo.reload!(first).prevent_download
      refute Repo.reload!(second).prevent_download
      assert Repo.reload!(first).download_prevented_reason == nil
      assert Repo.reload!(second).download_prevented_reason == nil
      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => first.id})
      assert_enqueued(worker: MediaDownloadWorker, args: %{"id" => second.id})
    end
  end

  describe "delete_source/2" do
    test "it deletes the source" do
      source = source_fixture()
      assert {:ok, %Source{}} = Sources.delete_source(source)
      assert_raise Ecto.NoResultsError, fn -> Sources.get_source!(source.id) end
    end

    test "it returns a source changeset" do
      source = source_fixture()
      assert %Ecto.Changeset{} = Sources.change_source(source)
    end

    test "deletion also deletes all associated tasks" do
      source = source_fixture()
      task = task_fixture(source_id: source.id)

      assert {:ok, %Source{}} = Sources.delete_source(source)
      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(task) end
    end

    test "deletion also deletes all associated media items" do
      source = source_fixture()
      media_item = media_item_fixture(source_id: source.id)

      assert {:ok, %Source{}} = Sources.delete_source(source)
      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(media_item) end
    end

    test "deletion does not delete media files by default" do
      source = source_fixture()
      media_item = media_item_with_attachments(%{source_id: source.id})

      assert {:ok, %Source{}} = Sources.delete_source(source)
      assert File.exists?(media_item.media_filepath)
    end

    test "deletes the source's metadata files" do
      stub(HTTPClientMock, :get, fn _url, _headers, _opts -> {:ok, ""} end)
      source = Repo.preload(source_fixture(), :metadata)

      update_attrs = %{
        metadata: %{
          metadata_filepath: MetadataFileHelpers.compress_and_store_metadata_for(source, %{})
        }
      }

      {:ok, updated_source} = Sources.update_source(source, update_attrs)

      assert {:ok, _} = Sources.delete_source(updated_source)
      refute File.exists?(updated_source.metadata.metadata_filepath)
    end

    test "does not delete the source's non-metadata files" do
      filepath = FilesystemUtils.generate_metadata_tmpfile(:nfo)
      source = source_fixture(%{nfo_filepath: filepath})

      assert {:ok, _} = Sources.delete_source(source)
      assert File.exists?(filepath)

      File.rm!(filepath)
    end
  end

  describe "delete_source/2 when deleting files" do
    setup do
      stub(UserScriptRunnerMock, :run, fn _event_type, _data -> {:ok, "", 0} end)

      :ok
    end

    test "deletes source and media_items" do
      source = source_fixture()
      media_item = media_item_with_attachments(%{source_id: source.id})

      assert {:ok, %Source{}} = Sources.delete_source(source, delete_files: true)

      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(media_item) end
      assert_raise Ecto.NoResultsError, fn -> Repo.reload!(source) end
    end

    test "also deletes media files" do
      source = source_fixture()
      media_item = media_item_with_attachments(%{source_id: source.id})

      assert {:ok, %Source{}} = Sources.delete_source(source, delete_files: true)

      refute File.exists?(media_item.media_filepath)
    end

    test "preserves media and channel artwork referenced by another acquisition" do
      video_id = "QDaiASMR001"
      nfo_path = FilesystemUtils.generate_metadata_tmpfile(:nfo)
      File.write!(nfo_path, "shared channel metadata")

      single = source_fixture(%{collection_type: :video, collection_id: video_id, nfo_filepath: nfo_path})
      channel = source_fixture(%{nfo_filepath: nfo_path})

      original = media_item_with_attachments(%{source_id: single.id, media_id: video_id})

      subscribed =
        media_item_fixture(%{source_id: channel.id, media_id: video_id, media_filepath: original.media_filepath})

      bytes = File.read!(original.media_filepath)

      assert {:ok, _} = Sources.delete_source(single, delete_files: true)
      assert Repo.reload!(subscribed).media_filepath == original.media_filepath
      assert File.read!(subscribed.media_filepath) == bytes
      assert File.read!(nfo_path) == "shared channel metadata"

      assert {:ok, _} = Sources.delete_source(channel, delete_files: true)
      refute File.exists?(subscribed.media_filepath)
      refute File.exists?(nfo_path)
    end

    test "deletes the source's non-metadata files" do
      filepath = FilesystemUtils.generate_metadata_tmpfile(:nfo)
      source = source_fixture(%{nfo_filepath: filepath})

      assert {:ok, _} = Sources.delete_source(source, delete_files: true)

      refute File.exists?(filepath)
    end
  end

  describe "change_source/3" do
    test "it returns a changeset" do
      source = source_fixture()

      assert %Ecto.Changeset{} = Sources.change_source(source)
    end
  end

  describe "change_source/3 when testing regex validation" do
    test "succeeds when a valid regex is provided" do
      source = source_fixture()

      assert %{errors: []} = Sources.change_source(source, %{title_filter_regex: "(?i)^How to Bike$"})
    end

    test "succeeds when a regex is set back to nil" do
      source = source_fixture(%{title_filter_regex: "(?i)^How to Bike$"})

      assert %{errors: []} = Sources.change_source(source, %{title_filter_regex: nil})
    end

    test "fails when an invalid regex is provided" do
      source = source_fixture()

      changeset = Sources.change_source(source, %{title_filter_regex: "*FOO"})

      assert "is invalid" in errors_on(changeset).title_filter_regex
    end
  end

  describe "change_source/3 when testing min/max duration validations" do
    test "succeeds if min and max are nil" do
      source = source_fixture()

      assert %{errors: []} = Sources.change_source(source, %{min_duration_seconds: nil, max_duration_seconds: nil})
    end

    test "succeeds if either min or max is nil" do
      source = source_fixture()

      assert %{errors: []} = Sources.change_source(source, %{min_duration_seconds: nil, max_duration_seconds: 100})
      assert %{errors: []} = Sources.change_source(source, %{min_duration_seconds: 100, max_duration_seconds: nil})
    end

    test "succeeds if min is less than max" do
      source = source_fixture()

      assert %{errors: []} = Sources.change_source(source, %{min_duration_seconds: 100, max_duration_seconds: 200})
    end

    test "fails if min is greater than or equal to max" do
      source = source_fixture()

      assert %{errors: [_]} = Sources.change_source(source, %{min_duration_seconds: 200, max_duration_seconds: 100})
      assert %{errors: [_]} = Sources.change_source(source, %{min_duration_seconds: 100, max_duration_seconds: 100})
    end
  end

  describe "change_source/3 when testing index cutoff date validation" do
    test "succeeds if either cutoff date is nil" do
      source = source_fixture()

      assert %{errors: []} = Sources.change_source(source, %{index_cutoff_date: nil, download_cutoff_date: nil})
      assert %{errors: []} = Sources.change_source(source, %{index_cutoff_date: ~D[2026-07-01]})
      assert %{errors: []} = Sources.change_source(source, %{download_cutoff_date: ~D[2026-07-01]})
    end

    test "succeeds if the index cutoff is on or before the download cutoff" do
      source = source_fixture()

      assert %{errors: []} =
               Sources.change_source(source, %{
                 index_cutoff_date: ~D[2026-06-24],
                 download_cutoff_date: ~D[2026-07-01]
               })

      assert %{errors: []} =
               Sources.change_source(source, %{
                 index_cutoff_date: ~D[2026-07-01],
                 download_cutoff_date: ~D[2026-07-01]
               })
    end

    test "fails if the index cutoff is after the download cutoff" do
      source = source_fixture()

      changeset =
        Sources.change_source(source, %{
          index_cutoff_date: ~D[2026-07-15],
          download_cutoff_date: ~D[2026-07-01]
        })

      assert "must be on or before the download cutoff date" in errors_on(changeset).index_cutoff_date
    end
  end

  describe "effective_download_cutoff_date/2" do
    test "prefers a fixed download cutoff date" do
      source = source_fixture(%{download_cutoff_date: ~D[2026-07-01]})

      assert Source.effective_download_cutoff_date(source, ~D[2026-11-24]) == ~D[2026-07-01]
    end

    test "resolves rolling days relative to the given today" do
      source = source_fixture(%{download_cutoff_days: 30})

      assert Source.effective_download_cutoff_date(source, ~D[2026-11-24]) == ~D[2026-10-25]
      assert Source.effective_download_cutoff_date(source, ~D[2026-12-01]) == ~D[2026-11-01]
    end

    test "returns nil when neither cutoff is set" do
      source = source_fixture(%{download_cutoff_date: nil, download_cutoff_days: nil})

      assert is_nil(Source.effective_download_cutoff_date(source, ~D[2026-11-24]))
    end

    test "reads the effective cutoff from a changeset" do
      source = source_fixture()
      changeset = Sources.change_source(source, %{download_cutoff_days: 30})

      assert Source.effective_download_cutoff_date(changeset, ~D[2026-11-24]) == ~D[2026-10-25]
    end
  end

  describe "change_source/3 when testing download cutoff validations" do
    test "rejects a fixed date and rolling days together" do
      source = source_fixture()

      changeset =
        Sources.change_source(source, %{download_cutoff_date: ~D[2026-07-01], download_cutoff_days: 30})

      assert "must be blank when a download cutoff date is set" in errors_on(changeset).download_cutoff_days
    end

    test "rejects zero or negative rolling days" do
      source = source_fixture()

      assert %{errors: [_]} = Sources.change_source(source, %{download_cutoff_days: 0})
      assert %{errors: [_]} = Sources.change_source(source, %{download_cutoff_days: -1})
    end

    test "accepts positive rolling days" do
      source = source_fixture()

      assert %{errors: []} = Sources.change_source(source, %{download_cutoff_days: 30})
    end

    test "rejects an index cutoff after the rolling download cutoff" do
      source = source_fixture()
      today = Date.utc_today()

      changeset = Sources.change_source(source, %{index_cutoff_date: today, download_cutoff_days: 30})

      assert "must be on or before the download cutoff date" in errors_on(changeset).index_cutoff_date
    end

    test "accepts an index cutoff on the rolling download cutoff" do
      source = source_fixture()
      effective_cutoff = Date.utc_today() |> Date.add(-30)

      changeset = Sources.change_source(source, %{index_cutoff_date: effective_cutoff, download_cutoff_days: 30})

      assert %{errors: []} = changeset
    end
  end

  describe "change_source/3 when testing title language validation" do
    test "succeeds with language codes yt-dlp supports" do
      source = source_fixture()

      Enum.each(~w(en ja pt-PT zh-CN es-419 sr-Latn), fn code ->
        assert %{errors: []} = Sources.change_source(source, %{title_language: code})
      end)
    end

    test "maps any letter case to the spelling yt-dlp requires" do
      source = source_fixture()

      assert %{changes: %{title_language: "zh-CN"}} = Sources.change_source(source, %{title_language: "zh-cn"})
      assert %{changes: %{title_language: "pt-PT"}} = Sources.change_source(source, %{title_language: "PT-pt"})
      assert %{changes: %{title_language: "en"}} = Sources.change_source(source, %{title_language: "EN"})
    end

    test "exposes a catalog with unique codes matching accepted title languages" do
      options = Pinchflat.Sources.Source.title_language_options()
      codes = Enum.map(options, fn {_label, code} -> code end)

      assert length(codes) == 83
      assert length(Enum.uniq(codes)) == 83
      assert {"Portuguese - Portugal (pt-PT)", "pt-PT"} in options
      assert {"Hebrew (iw)", "iw"} in options

      source = source_fixture()

      Enum.each(codes, fn code ->
        assert %{errors: []} = Sources.change_source(source, %{title_language: code})
      end)
    end

    test "succeeds when the language is blank or set back to nil" do
      source = source_fixture(%{title_language: "ja"})

      assert %{errors: []} = Sources.change_source(source, %{title_language: nil})
      assert %{errors: []} = Sources.change_source(source, %{title_language: ""})
    end

    test "fails with invalid language codes" do
      source = source_fixture()

      Enum.each(["english", "e", "en_US", "pt-br", "zh-hans", "; rm"], fn code ->
        changeset = Sources.change_source(source, %{title_language: code})

        assert "must be a YouTube language code such as en, ja, pt-PT or zh-CN" in errors_on(changeset).title_language
      end)
    end
  end

  describe "change_source/3 when testing original_url validation" do
    test "succeeds when an original URL is valid" do
      source = source_fixture()

      valid_urls = [
        "https://www.youtube.com/channel/UCkRfArvrzheW2E7b6SVT7vQ",
        "https://www.youtube.com/channel/UCkRfArvrzheW2E7b6SVT7vQ/videos",
        "https://www.youtube.com/@youtubecreators/featured",
        "https://www.youtube.com/@youtubecreators",
        "https://www.youtube.com/c/YouTubeCreators",
        "https://www.youtube.com/user/YouTubeCreators",
        "https://www.youtube.com/YouTubeCreators",
        "https://www.youtube.com/playlist?list=PLpjK416fmKwRtq-9-O_NbZlkW0k6zu2Wn",
        "https://www.youtube.com/playlist?list=UUkRfArvrzheW2E7b6SVT7vQ",
        "https://www.youtube.com/watch?v=72maj9FLQZI",
        "https://youtu.be/72maj9FLQZI",
        "https://www.youtube.com/shorts/Dq0eH-ZhQTU",
        "https://www.youtube.com/embed/X64LHlfx4qg"
      ]

      Enum.each(valid_urls, fn url ->
        assert %{errors: []} = Sources.change_source(source, %{original_url: url})
      end)
    end

    test "fails when a YouTube URL is not a supported channel, playlist, or single video URL" do
      source = source_fixture()

      invalid_urls = [
        "https://www.youtube.com/feed/subscriptions",
        "https://www.youtube.com/results?search_query=pinchflat",
        "https://www.youtube.com/watch",
        "https://youtu.be/"
      ]

      Enum.each(invalid_urls, fn url ->
        assert %{errors: [_]} = Sources.change_source(source, %{original_url: url})
      end)
    end

    test "passes when a non-youtube link is provided" do
      source = source_fixture()

      valid_urls = [
        "https://www.example.com",
        "https://www.example.com/playlist",
        "https://www.example.com/channel",
        "https://www.example.com/user",
        "https://www.example.com/watch?v=72maj9FLQZI",
        "https://www.example.com/embed/X64LHlfx4qg"
      ]

      Enum.each(valid_urls, fn url ->
        assert %{errors: []} = Sources.change_source(source, %{original_url: url})
      end)
    end
  end

  describe "change_source/3 when testing keep newest count validation" do
    test "accepts nil and positive counts" do
      source = source_fixture()

      assert %{errors: []} = Sources.change_source(source, %{keep_newest_count: nil})
      assert %{errors: []} = Sources.change_source(source, %{keep_newest_count: 1})
      assert %{errors: []} = Sources.change_source(source, %{keep_newest_count: 50})
    end

    test "rejects zero and negative counts" do
      source = source_fixture()

      assert "must be greater than 0" in errors_on(Sources.change_source(source, %{keep_newest_count: 0})).keep_newest_count

      assert "must be greater than 0" in errors_on(Sources.change_source(source, %{keep_newest_count: -1})).keep_newest_count
    end

    test "persists an accepted count" do
      source = source_fixture()

      assert {:ok, %Source{keep_newest_count: 3}} =
               Sources.update_source(source, %{keep_newest_count: 3}, run_post_commit_tasks: false)
    end
  end

  defp playlist_mock(_url, :get_source_details, _opts, _ot, _addl) do
    {:ok, playlist_return()}
  end

  defp channel_mock(_url, :get_source_details, _opts, _ot, _addl) do
    {:ok, channel_return()}
  end

  defp video_mock(_url, :get_source_details, _opts, _ot, _addl) do
    {:ok, video_return()}
  end

  defp playlist_return do
    Phoenix.json_library().encode!(%{
      channel: nil,
      channel_id: nil,
      playlist_id: "some_playlist_id_#{:rand.uniform(1_000_000)}",
      playlist_title: "some playlist name"
    })
  end

  defp channel_return do
    channel_id = "some_channel_id_#{:rand.uniform(1_000_000)}"

    Phoenix.json_library().encode!(%{
      channel: "some channel name",
      channel_id: channel_id,
      playlist_id: channel_id,
      playlist_title: "some channel name - videos"
    })
  end

  defp video_return do
    Phoenix.json_library().encode!(%{
      id: "72maj9FLQZI",
      title: "some one-off video",
      channel: "some channel name",
      channel_id: "some_channel_id_12345678",
      playlist_id: nil,
      playlist_title: nil,
      filename: "/tmp/test/media/some-one-off-video.mp4"
    })
  end

  describe "test_title_filter/2 with title filter builder regexes" do
    # Regexes as the source form's title filter builder writes them, checked with the
    # database matcher that decides downloads (SQLite or PostgreSQL, whichever this run uses)
    test "keeps whole words and ignores case for non-Latin words" do
      regex = "(?i)^(?=.*(?<!\\w)[оО][бБ][зЗ][оО][рР](?!\\w)).*$"

      assert {:ok, results} = Sources.test_title_filter(regex, ["Новый обзор", "НОВЫЙ ОБЗОР", "Обзоры новинок"])
      assert Enum.map(results, & &1.match) == [true, true, false]
    end

    test "applies each word list's own case and whole-word settings" do
      regex =
        "^(?=.*(?<!\\w)[Оо][бБ][зЗ][оО][рР](?!\\w))(?=.*(?:(?<!\\w)Review(?!\\w)))" <>
          "(?!.*(?:(?<!\\w)[cC][aA][fF][éÉ](?!\\w))).*$"

      titles = ["ОБЗОР and Review", "обзор and review", "Обзор Review at CAFÉ", "Обзор Review at cafés"]

      assert {:ok, results} = Sources.test_title_filter(regex, titles)
      assert Enum.map(results, & &1.match) == [true, false, false, true]
    end
  end

  describe "text filter settings" do
    test "default to either filter being enough" do
      assert source_fixture().text_filter_operator == :or
    end

    test "rejects an unknown or missing operator" do
      source = source_fixture()
      assert {:error, _} = Sources.update_source(source, %{text_filter_operator: "xor"})
      assert {:error, _} = Sources.update_source(source, %{text_filter_operator: nil})
    end

    test "queues newly eligible media when the operator changes" do
      source =
        source_fixture(%{title_filter_regex: "bike", description_filter_regex: "repair", text_filter_operator: :and})

      media_item_fixture(%{source_id: source.id, media_filepath: nil, title: "Other", description: "Bike repair"})

      refute_enqueued(worker: MediaDownloadWorker)
      assert {:ok, _} = Sources.update_source(source, %{text_filter_operator: :or})
      assert_enqueued(worker: MediaDownloadWorker)
    end
  end

  describe "saved title filters" do
    test "create_saved_title_filter/1 stores a trimmed name and regex" do
      assert {:ok, filter} =
               Sources.create_saved_title_filter(%{"name" => "  No shorts ", "regex" => " (?i)^(?!.*shorts).*$ "})

      assert filter.name == "No shorts"
      assert filter.regex == "(?i)^(?!.*shorts).*$"
    end

    test "create_saved_title_filter/1 refuses a name another stored filter uses" do
      {:ok, first} = Sources.create_saved_title_filter(%{"name" => "Music", "regex" => "(?i)music"})

      assert {:error, changeset} = Sources.create_saved_title_filter(%{"name" => " Music ", "regex" => "(?i)live"})
      assert "is already used by another stored filter" in errors_on(changeset).name
      assert [%{id: id, regex: "(?i)music"}] = Sources.list_saved_title_filters()
      assert id == first.id
    end

    test "create_saved_title_filter/1 requires a name and a regex" do
      assert {:error, changeset} = Sources.create_saved_title_filter(%{"name" => " ", "regex" => ""})

      assert "can't be blank" in errors_on(changeset).name
      assert "can't be blank" in errors_on(changeset).regex
    end

    test "create_saved_title_filter/1 rejects a regex the database cannot use" do
      assert {:error, changeset} = Sources.create_saved_title_filter(%{"name" => "Broken", "regex" => "(unclosed"})

      assert "is not a regex the database can use" in errors_on(changeset).regex
      assert Sources.list_saved_title_filters() == []
    end

    test "update_saved_title_filter/2 replaces the regex and keeps the name" do
      {:ok, filter} = Sources.create_saved_title_filter(%{"name" => "Music", "regex" => "(?i)music"})

      assert {:ok, updated} =
               Sources.update_saved_title_filter(filter.id, %{"name" => "Renamed", "regex" => "(?i)live"})

      assert updated.id == filter.id
      assert [%{name: "Music", regex: "(?i)live"}] = Sources.list_saved_title_filters()
    end

    test "update_saved_title_filter/2 checks the regex and reports a missing filter" do
      {:ok, filter} = Sources.create_saved_title_filter(%{"name" => "Music", "regex" => "(?i)music"})

      assert {:error, changeset} = Sources.update_saved_title_filter(filter.id, %{"regex" => "(unclosed"})
      assert "is not a regex the database can use" in errors_on(changeset).regex
      assert {:error, :not_found} = Sources.update_saved_title_filter(filter.id + 1, %{"regex" => "x"})
    end

    test "list_saved_title_filters/0 orders filters by name" do
      {:ok, _} = Sources.create_saved_title_filter(%{"name" => "Zebra", "regex" => "zebra"})
      {:ok, _} = Sources.create_saved_title_filter(%{"name" => "Apple", "regex" => "apple"})

      assert ["Apple", "Zebra"] = Enum.map(Sources.list_saved_title_filters(), & &1.name)
    end

    test "delete_saved_title_filter/1 deletes a filter" do
      {:ok, filter} = Sources.create_saved_title_filter(%{"name" => "Gone", "regex" => "gone"})

      assert {:ok, _} = Sources.delete_saved_title_filter(filter.id)
      assert Sources.list_saved_title_filters() == []
      assert {:error, :not_found} = Sources.delete_saved_title_filter(filter.id)
    end
  end

  describe "search_sources/2" do
    test "matches custom or collection names, ignoring case" do
      by_custom = source_fixture(%{custom_name: "Slow Kitchen"})
      by_collection = source_fixture(%{custom_name: "Other", collection_name: "The KITCHEN table"})
      _unrelated = source_fixture(%{custom_name: "Trail Notes", collection_name: "Trail Notes"})

      ids = "kitchen" |> Sources.search_sources() |> Enum.map(& &1.id) |> Enum.sort()

      assert ids == Enum.sort([by_custom.id, by_collection.id])
    end

    test "treats LIKE wildcards literally" do
      literal = source_fixture(%{custom_name: "100% Rock", collection_name: "100% Rock"})
      _other = source_fixture(%{custom_name: "1000 Rock", collection_name: "1000 Rock"})

      assert [%{id: id}] = Sources.search_sources("100%")
      assert id == literal.id
      assert Sources.search_sources("_") == []
    end

    test "respects the limit and returns nothing for a blank term" do
      for i <- 1..3, do: source_fixture(%{custom_name: "Limit source #{i}"})

      assert length(Sources.search_sources("limit source", limit: 2)) == 2
      assert Sources.search_sources(" ") == []
    end
  end

  describe "set_selected_sources_cookie_behaviour/2" do
    test "updates valid sources and skips incompatible player clients with the first reason" do
      first = source_fixture(%{custom_name: "Alpha", cookie_behaviour: :disabled})
      second = source_fixture(%{custom_name: "Bravo", cookie_behaviour: :when_needed})

      incompatible =
        source_fixture(%{custom_name: "Android Chan", player_client: :android, cookie_behaviour: :disabled})

      ids = Enum.map([first, second, incompatible], &to_string(&1.id))

      assert {:ok, %{updated: 2, skipped: 1, first_error: {^incompatible, changeset}}} =
               Sources.set_selected_sources_cookie_behaviour(ids, :all_operations)

      assert "does not support account cookies; set Cookie Behaviour to Disabled" in errors_on(changeset).player_client
      assert Repo.reload!(first).cookie_behaviour == :all_operations
      assert Repo.reload!(second).cookie_behaviour == :all_operations
      assert Repo.reload!(incompatible).cookie_behaviour == :disabled
    end

    test "rejects invalid cookie behaviour or invalid source selections" do
      source = source_fixture()

      assert {:error, :invalid_cookie_behaviour} =
               Sources.set_selected_sources_cookie_behaviour(["#{source.id}"], "bogus")

      assert {:error, :invalid_selection} = Sources.set_selected_sources_cookie_behaviour([], :when_needed)
    end
  end
end
