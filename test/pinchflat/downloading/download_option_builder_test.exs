defmodule Pinchflat.Downloading.DownloadOptionBuilderTest do
  use Pinchflat.DataCase
  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures
  import Pinchflat.ProfilesFixtures

  alias Pinchflat.Sources
  alias Pinchflat.Profiles
  alias Pinchflat.Settings
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.Downloading.DownloadOptionBuilder

  setup do
    media_profile = media_profile_fixture(%{output_path_template: "{{ title }}.%(ext)s"})
    source = source_fixture(%{media_profile_id: media_profile.id, custom_name: "my source"})
    media_item = Repo.preload(media_item_fixture(source_id: source.id), source: :media_profile)

    {:ok, media_item: media_item}
  end

  describe "build/1 when testing output options" do
    test "it generates an expanded output path based on the given template", %{media_item: media_item} do
      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/%(title)S.%(ext)s"} in res
    end

    test "it respects custom output path options", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{output_path_template: "{{ source_custom_name }}.%(ext)s"})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/#{media_item.source.custom_name}.%(ext)s"} in res
    end

    test "routes yt-dlp output under the per-item staging directory when requested", %{media_item: media_item} do
      staging_directory = "/tmp/test/staging/media-#{media_item.id}-unique"

      assert {:ok, res} = DownloadOptionBuilder.build(media_item, staging_directory: staging_directory)

      assert {:output, "#{staging_directory}/%(title)S.%(ext)s"} in res
    end

    test "respects custom media_item-related output path options", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{output_path_template: "{{ media_upload_date_index }}.%(ext)s"})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/99.%(ext)s"} in res
    end

    test "pads the playlist index to the width set in the template", %{media_item: media_item} do
      media_item = Repo.update!(Ecto.Changeset.change(media_item, playlist_index: 7))

      media_item =
        update_media_profile_attribute(media_item, %{
          output_path_template: "{{ media_playlist_index }}-{{ media_playlist_index:3 }}.%(ext)s"
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/07-007.%(ext)s"} in res
    end

    test "uses the translated title in the output path when present", %{media_item: media_item} do
      media_item = Repo.update!(Ecto.Changeset.change(media_item, translated_title: "Übersetzter Titel"))

      media_item =
        update_media_profile_attribute(media_item, %{output_path_template: "{{ translated_title }}.%(ext)s"})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/Übersetzter Titel.%(ext)s"} in res
    end

    test "falls back to the original title in the output path when translated_title is nil", %{
      media_item: media_item
    } do
      media_item = Repo.update!(Ecto.Changeset.change(media_item, title: "Original Title", translated_title: nil))

      media_item =
        update_media_profile_attribute(media_item, %{output_path_template: "{{ translated_title }}.%(ext)s"})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/Original Title.%(ext)s"} in res
    end

    test "builds title_episode and title_episode_season for matched, translated, fallback, and nil titles", %{
      media_item: media_item
    } do
      template =
        "Season {{ title_episode_season }}/S{{ title_episode_season }}E{{ title_episode }} - {{ title }}.{{ ext }}"

      media_item = update_media_profile_attribute(media_item, %{output_path_template: template})

      matched = Repo.update!(Ecto.Changeset.change(media_item, title: "My Show - Episode 2301 - Full Episode"))

      assert {:ok, res} = DownloadOptionBuilder.build(matched)
      assert {:output, "/tmp/test/media/Season 2300/S2300E2301 - %(title)S.%(ext)S"} in res

      padded =
        update_media_profile_attribute(matched, %{
          output_path_template: "S{{ title_episode_season:4 }}E{{ title_episode:4 }}.{{ ext }}"
        })

      padded = Repo.update!(Ecto.Changeset.change(padded, title: "Ep 7"))
      assert {:ok, res} = DownloadOptionBuilder.build(padded)
      assert {:output, "/tmp/test/media/S0000E0007.%(ext)S"} in res

      translated_only =
        Repo.update!(Ecto.Changeset.change(media_item, title: "Promo", translated_title: "Episode 5"))

      assert {:ok, res} = DownloadOptionBuilder.build(translated_only)
      assert {:output, "/tmp/test/media/Season 00/S00E05 - %(title)S.%(ext)S"} in res

      unmatched = Repo.update!(Ecto.Changeset.change(media_item, title: "Promo - Coming soon", translated_title: nil))
      assert {:ok, res} = DownloadOptionBuilder.build(unmatched)

      assert {:output,
              "/tmp/test/media/Season %(upload_date>%Y)S/S%(upload_date>%Y)SE%(upload_date>%m%d)S - %(title)S.%(ext)S"} in res

      source_with_block =
        Repo.update!(
          Ecto.Changeset.change(matched.source, %{
            episode_number_regex: ~S"Part\s+(\d+)",
            episode_season_block_size: 1000
          })
        )

      custom_item = %{
        Repo.update!(Ecto.Changeset.change(matched, title: "Part 2301"))
        | source: %{source_with_block | media_profile: matched.source.media_profile}
      }

      assert {:ok, res} = DownloadOptionBuilder.build(custom_item)
      assert {:output, "/tmp/test/media/Season 2000/S2000E2301 - %(title)S.%(ext)S"} in res

      preview_source = %Pinchflat.Sources.Source{
        media_profile: media_item.source.media_profile,
        custom_name: "Preview",
        collection_name: "Preview",
        collection_id: "UC123",
        collection_type: :channel
      }

      assert "/tmp/test/media/Season %(upload_date>%Y)S/S%(upload_date>%Y)SE%(upload_date>%m%d)S - %(title)S.%(ext)S" =
               DownloadOptionBuilder.build_output_path_for(preview_source)
    end

    test "escapes a path-unsafe translated title as a literal component", %{media_item: media_item} do
      media_item = Repo.update!(Ecto.Changeset.change(media_item, translated_title: "Titel/Eins"))

      media_item =
        update_media_profile_attribute(media_item, %{output_path_template: "{{ translated_title }}.%(ext)s"})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/Titel_Eins.%(ext)s"} in res
    end

    test "applies restricted filenames to the template's own text", %{media_item: media_item} do
      Settings.set(restrict_filenames: true)

      media_item =
        update_media_profile_attribute(media_item, %{
          output_path_template: "{{ source_custom_name }}/{{ upload_yyyy_mm_dd }} - {{ title }}.{{ ext }}"
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/my source/%(upload_date>%Y-%m-%d)S_-_%(title)S.%(ext)S"} in res
    end

    test "keeps a non-Latin source name as its folder when filenames are restricted", %{media_item: media_item} do
      Settings.set(restrict_filenames: true)
      Repo.update!(Ecto.Changeset.change(media_item.source, custom_name: "Лонгплей"))

      media_item =
        update_media_profile_attribute(media_item, %{
          output_path_template: "{{ source_custom_name }}/{{ title }}.{{ ext }}"
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/Лонгплей/%(title)S.%(ext)S"} in res
    end

    test "leaves spaces in the template's own text when filenames aren't restricted", %{media_item: media_item} do
      Settings.set(restrict_filenames: false)

      media_item =
        update_media_profile_attribute(media_item, %{
          output_path_template: "{{ upload_yyyy_mm_dd }} - {{ title }}.{{ ext }}"
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/%(upload_date>%Y-%m-%d)S - %(title)S.%(ext)S"} in res
    end

    test "rejects a template that escapes the media root even without staging", %{media_item: item} do
      source = %{item.source | output_path_template_override: "../outside/{{ title }}.{{ ext }}"}

      assert_raise ArgumentError, "output path escapes the media directory", fn ->
        DownloadOptionBuilder.build_output_path_for(source)
      end
    end

    test "treats source names as literal components", %{media_item: item} do
      source = %{
        item.source
        | custom_name: "../../outside",
          collection_name: "%(title)s",
          output_path_template_override: "{{ source_custom_name }}/{{ source_collection_name }}/{{ title }}.{{ ext }}"
      }

      assert DownloadOptionBuilder.build_output_path_for(source) ==
               "/tmp/test/media/.._.._outside/%%(title)s/%(title)S.%(ext)S"
    end

    test "uses source's output override if present", %{media_item: media_item} do
      source = media_item.source
      {:ok, _} = Sources.update_source(source, %{output_path_template_override: "override.%(ext)s"})

      media_item =
        media_item
        |> Repo.reload()
        |> Repo.preload(source: :media_profile)

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "/tmp/test/media/override.%(ext)s"} in res
    end
  end

  describe "build/1 when testing default options" do
    test "it includes default options", %{media_item: media_item} do
      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert :no_progress in res
      assert :force_overwrites in res
      assert {:parse_metadata, "%(upload_date>%Y-%m-%d)s:(?P<meta_date>.+)"} in res
    end

    test "includes override options if specified", %{media_item: media_item} do
      assert {:ok, res} = DownloadOptionBuilder.build(media_item, overwrite_behaviour: :no_force_overwrites)

      refute :force_overwrites in res
      assert :no_force_overwrites in res
    end

    test "does not add an extractor argument for the default player client", %{media_item: media_item} do
      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      refute Enum.any?(res, &match?({:extractor_args, "youtube:player-client=" <> _}, &1))
    end

    test "maps a source player client to a typed extractor argument", %{media_item: media_item} do
      media_item = put_in(media_item.source.player_client, :android)

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:extractor_args, "youtube:player-client=android"} in res
    end

    test "adds the typed PO-token provider argument only when configured", %{media_item: media_item} do
      original_url = Application.get_env(:pinchflat, :po_token_provider_url)
      on_exit(fn -> Application.put_env(:pinchflat, :po_token_provider_url, original_url) end)

      Application.put_env(:pinchflat, :po_token_provider_url, "http://pot-provider:4416")

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:extractor_args, "youtubepot-bgutilhttp:base_url=http://pot-provider:4416"} in res
    end
  end

  describe "build/1 when testing subtitle options" do
    test "includes :write_subs option when specified", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{download_subs: true})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert :write_subs in res
    end

    test "forces SRT format when download_subs is true", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{download_subs: true})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:convert_subs, "srt"} in res
    end

    test "includes :write_auto_subs option when specified", %{media_item: media_item} do
      media_item_1 = update_media_profile_attribute(media_item, %{download_subs: true, download_auto_subs: true})
      media_item_2 = update_media_profile_attribute(media_item, %{embed_subs: true, download_auto_subs: true})

      assert {:ok, res_1} = DownloadOptionBuilder.build(media_item_1)
      assert {:ok, res_2} = DownloadOptionBuilder.build(media_item_2)

      assert :write_auto_subs in res_1
      assert :write_auto_subs in res_2
    end

    test "doesn't include :write_auto_subs option when download_subs and embed_subs is false", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{
          download_subs: false,
          embed_subs: false,
          download_auto_subs: true
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      refute :write_auto_subs in res
    end

    test "includes :embed_subs option when specified", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{embed_subs: true})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert :embed_subs in res
    end

    test "doesn't include :embed_subs option when preferred_resolution is :audio", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{embed_subs: true, preferred_resolution: :audio})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      refute :embed_subs in res
    end

    test "includes sub_langs option when download_subs is true", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{download_subs: true, sub_langs: "en"})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:sub_langs, "en"} in res
    end

    test "includes sub_langs option when embed_subs is true", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{embed_subs: true, sub_langs: "en"})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:sub_langs, "en"} in res
    end

    test "doesn't include sub_langs option when neither downloading nor embedding", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{embed_subs: false, download_subs: false, sub_langs: "en"})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      refute {:sub_langs, "en"} in res
    end
  end

  describe "build/1 when testing thumbnail options" do
    test "includes :write_thumbnail option when specified", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{download_thumbnail: true})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert :write_thumbnail in res
    end

    test "matches the thumbnail name to the media name when download_thumbnail is true", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{download_thumbnail: true})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "thumbnail:/tmp/test/media/%(title)S.%(ext)s"} in res
    end

    test "matches the thumbnail name to the source's output path override, if present", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{download_thumbnail: true})
      {:ok, _} = Sources.update_source(media_item.source, %{output_path_template_override: "override.%(ext)s"})

      media_item =
        media_item
        |> Repo.reload()
        |> Repo.preload(source: :media_profile)

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:output, "thumbnail:/tmp/test/media/override.%(ext)s"} in res
    end

    test "converts thumbnail to jpg when download_thumbnail is true", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{download_thumbnail: true})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:convert_thumbnail, "jpg"} in res
    end

    test "converts thumbnail to webp when thumbnail_format is webp", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{
          download_thumbnail: true,
          embed_thumbnail: true,
          thumbnail_format: :webp
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:convert_thumbnail, "webp"} in res
      refute {:convert_thumbnail, "jpg"} in res
    end

    test "omits convert_thumbnail when thumbnail_format is native", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{
          download_thumbnail: true,
          embed_thumbnail: true,
          thumbnail_format: :native
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert :write_thumbnail in res
      assert :embed_thumbnail in res
      refute Keyword.has_key?(res, :convert_thumbnail)
    end

    test "includes :embed_thumbnail option when specified", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{embed_thumbnail: true})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert :embed_thumbnail in res
    end

    test "convertes thumbnail to jpg when embed_thumbnail is true", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{embed_thumbnail: true})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:convert_thumbnail, "jpg"} in res
    end

    test "doesn't include these options when not specified", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{embed_thumbnail: false, download_thumbnail: false})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      refute :write_thumbnail in res
      refute :embed_thumbnail in res
    end
  end

  describe "build/1 when testing metadata options" do
    test "includes :write_info_json option when specified", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{download_metadata: true})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert :write_info_json in res
      assert :clean_info_json in res
    end

    test "includes :embed_metadata option when specified", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{embed_metadata: true})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert :embed_metadata in res
    end

    test "doesn't include these options when not specified", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{embed_metadata: false, download_metadata: false})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      refute :write_info_json in res
      refute :clean_info_json in res
      refute :embed_metadata in res
    end
  end

  describe "build/1 when testing media quality and format options" do
    # There are more tests inside QualityOptionBuilderTest
    # This is essenitally just testing that we implement that module correctly

    test "includes video options for video profiles", %{media_item: media_item} do
      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:format_sort, "res:1080,+codec:avc:m4a"} in res
      assert {:remux_video, "mp4"} in res
    end

    test "includes quality options for audio only", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{preferred_resolution: :audio})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert :extract_audio in res
      assert {:format_sort, "+acodec:m4a"} in res

      refute {:remux_video, "mp4"} in res
    end
  end

  describe "build/1 when testing sponsorblock options" do
    test "includes :sponsorblock_remove option when specified", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{
          sponsorblock_remove_categories: ["sponsor", "intro"]
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:sponsorblock_remove, "sponsor,intro"} in res
      refute Keyword.has_key?(res, :postprocessor_args)
      refute Keyword.has_key?(res, :sponsorblock_mark)
    end

    test "includes :sponsorblock_mark option when specified", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{
          sponsorblock_mark_categories: ["sponsor", "intro"]
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:sponsorblock_mark, "sponsor,intro"} in res
      refute Keyword.has_key?(res, :sponsorblock_remove)
    end

    test "includes both options when different categories use different actions", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{
          sponsorblock_remove_categories: ["sponsor", "selfpromo"],
          sponsorblock_mark_categories: ["intro", "outro"]
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:sponsorblock_remove, "sponsor,selfpromo"} in res
      assert {:sponsorblock_mark, "intro,outro"} in res
    end

    test "does not include any sponsorblock options without categories", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{
          sponsorblock_remove_categories: [],
          sponsorblock_mark_categories: []
        })

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      refute Keyword.has_key?(res, :sponsorblock_remove)
      refute Keyword.has_key?(res, :sponsorblock_mark)
      refute :sponsorblock_remove in res
      refute :sponsorblock_mark in res
    end
  end

  describe "build/1 when a source overrides sponsorblock categories" do
    test "does not re-encode if the source disables removal", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{
          sponsorblock_accurate_cuts: true,
          sponsorblock_remove_categories: ["sponsor"],
          sponsorblock_mark_categories: ["intro"]
        })

      media_item = update_source_attribute(media_item, %{sponsorblock_remove_categories: []})

      assert {:ok, opts} = DownloadOptionBuilder.build(media_item)
      assert {:sponsorblock_mark, "intro"} in opts
      refute Keyword.has_key?(opts, :postprocessor_args)
    end

    test "inherits the profile's categories when the source does not override them", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{sponsorblock_remove_categories: ["sponsor"]})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:sponsorblock_remove, "sponsor"} in res
    end

    test "uses the source's categories instead of the profile's", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{sponsorblock_remove_categories: ["sponsor"]})

      media_item = update_source_attribute(media_item, %{sponsorblock_remove_categories: ["intro"]})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      assert {:sponsorblock_remove, "intro"} in res
      refute {:sponsorblock_remove, "sponsor"} in res
    end

    test "an empty source list removes the flag even when the profile sets it", %{media_item: media_item} do
      media_item = update_media_profile_attribute(media_item, %{sponsorblock_remove_categories: ["sponsor"]})
      media_item = update_source_attribute(media_item, %{sponsorblock_remove_categories: []})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      refute Keyword.has_key?(res, :sponsorblock_remove)
    end

    test "mark and remove inherit independently", %{media_item: media_item} do
      media_item =
        update_media_profile_attribute(media_item, %{
          sponsorblock_remove_categories: ["sponsor"],
          sponsorblock_mark_categories: ["intro"]
        })

      media_item = update_source_attribute(media_item, %{sponsorblock_remove_categories: []})

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      refute Keyword.has_key?(res, :sponsorblock_remove)
      assert {:sponsorblock_mark, "intro"} in res
    end
  end

  describe "build/1 when testing config file options" do
    setup do
      base_dir = Path.join(Application.get_env(:pinchflat, :extras_directory), "yt-dlp-configs")

      {:ok, %{base_dir: base_dir}}
    end

    test "includes base config file if it's present", %{media_item: media_item, base_dir: base_dir} do
      filepath = Path.join(base_dir, "base-config.txt")

      FilesystemUtils.write_p!(filepath, "base config")

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)
      assert {:config_locations, filepath} in res
    end

    test "includes media profile config file if it's present", %{media_item: media_item, base_dir: base_dir} do
      media_profile = media_item.source.media_profile
      filepath = Path.join(base_dir, "media-profile-#{media_profile.id}-config.txt")

      FilesystemUtils.write_p!(filepath, "profile config")

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)
      assert {:config_locations, filepath} in res
    end

    test "includes source config file if it's present", %{media_item: media_item, base_dir: base_dir} do
      source = media_item.source
      filepath = Path.join(base_dir, "source-#{source.id}-config.txt")

      FilesystemUtils.write_p!(filepath, "profile config")

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)
      assert {:config_locations, filepath} in res
    end

    test "includes media item config file if it's present", %{media_item: media_item, base_dir: base_dir} do
      filepath = Path.join(base_dir, "media-item-#{media_item.id}-config.txt")

      FilesystemUtils.write_p!(filepath, "media item config")

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)
      assert {:config_locations, filepath} in res
    end

    test "does not include config file options if they are not present", %{media_item: media_item} do
      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      refute :config_locations in res
    end

    test "does not return a config file if it's blank", %{media_item: media_item, base_dir: base_dir} do
      filepath = Path.join(base_dir, "base-config.txt")

      FilesystemUtils.write_p!(filepath, " \n \n ")

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)
      refute :config_locations in res
    end

    test "returns config files in order of precedence", %{media_item: media_item, base_dir: base_dir} do
      source = media_item.source
      media_profile = source.media_profile

      base_filepath = Path.join(base_dir, "base-config.txt")
      source_filepath = Path.join(base_dir, "source-#{source.id}-config.txt")
      media_item_filepath = Path.join(base_dir, "media-item-#{media_item.id}-config.txt")
      media_profile_filepath = Path.join(base_dir, "media-profile-#{media_profile.id}-config.txt")

      FilesystemUtils.write_p!(base_filepath, "config")
      FilesystemUtils.write_p!(source_filepath, "config")
      FilesystemUtils.write_p!(media_item_filepath, "config")
      FilesystemUtils.write_p!(media_profile_filepath, "config")

      assert {:ok, res} = DownloadOptionBuilder.build(media_item)

      expected_order = [
        {:config_locations, base_filepath},
        {:config_locations, media_profile_filepath},
        {:config_locations, source_filepath},
        {:config_locations, media_item_filepath}
      ]

      assert Enum.filter(res, fn
               {:config_locations, _} -> true
               _ -> false
             end) == expected_order
    end
  end

  describe "build_config_file_options_for/1" do
    setup do
      base_dir = Path.join(Application.get_env(:pinchflat, :extras_directory), "yt-dlp-configs")

      # Other describes in this file write config files without cleaning up, so
      # start from a known-empty directory rather than inheriting their files.
      File.rm_rf(base_dir)
      on_exit(fn -> File.rm_rf(base_dir) end)

      {:ok, %{base_dir: base_dir}}
    end

    test "returns [] for a media item with no config files", %{media_item: media_item} do
      assert DownloadOptionBuilder.build_config_file_options_for(media_item) == []
    end

    test "returns [] for a source with no config files", %{media_item: media_item} do
      assert DownloadOptionBuilder.build_config_file_options_for(media_item.source) == []
    end

    test "returns [] for unsupported input" do
      assert DownloadOptionBuilder.build_config_file_options_for(nil) == []
      assert DownloadOptionBuilder.build_config_file_options_for(%{}) == []
    end

    test "returns [] when the only file is blank", %{media_item: media_item, base_dir: base_dir} do
      FilesystemUtils.write_p!(Path.join(base_dir, "base-config.txt"), " \n \n ")

      assert DownloadOptionBuilder.build_config_file_options_for(media_item) == []
    end

    test "a media item uses its item, source, profile and base files", %{media_item: media_item, base_dir: base_dir} do
      source = media_item.source
      media_profile = source.media_profile

      base_filepath = Path.join(base_dir, "base-config.txt")
      source_filepath = Path.join(base_dir, "source-#{source.id}-config.txt")
      media_item_filepath = Path.join(base_dir, "media-item-#{media_item.id}-config.txt")
      media_profile_filepath = Path.join(base_dir, "media-profile-#{media_profile.id}-config.txt")

      for filepath <- [base_filepath, source_filepath, media_item_filepath, media_profile_filepath] do
        FilesystemUtils.write_p!(filepath, "-o /from-file/%(title)s.%(ext)s")
      end

      assert DownloadOptionBuilder.build_config_file_options_for(media_item) == [
               {:config_locations, base_filepath},
               {:config_locations, media_profile_filepath},
               {:config_locations, source_filepath},
               {:config_locations, media_item_filepath}
             ]
    end

    test "a source uses only the source, profile and base files", %{media_item: media_item, base_dir: base_dir} do
      source = media_item.source
      media_profile = source.media_profile

      base_filepath = Path.join(base_dir, "base-config.txt")
      source_filepath = Path.join(base_dir, "source-#{source.id}-config.txt")
      media_profile_filepath = Path.join(base_dir, "media-profile-#{media_profile.id}-config.txt")

      for filepath <- [base_filepath, source_filepath, media_profile_filepath] do
        FilesystemUtils.write_p!(filepath, "-o /from-file/%(title)s.%(ext)s")
      end

      # A media-item file must not leak into a source-only prediction.
      FilesystemUtils.write_p!(Path.join(base_dir, "media-item-#{media_item.id}-config.txt"), "config")

      assert DownloadOptionBuilder.build_config_file_options_for(source) == [
               {:config_locations, base_filepath},
               {:config_locations, media_profile_filepath},
               {:config_locations, source_filepath}
             ]
    end

    test "emits the same options as build/2 for the same item", %{media_item: media_item, base_dir: base_dir} do
      source = media_item.source

      base_filepath = Path.join(base_dir, "base-config.txt")
      source_filepath = Path.join(base_dir, "source-#{source.id}-config.txt")

      FilesystemUtils.write_p!(base_filepath, "config")
      FilesystemUtils.write_p!(source_filepath, "config")

      {:ok, download_options} = DownloadOptionBuilder.build(media_item)

      assert Enum.filter(download_options, &match?({:config_locations, _}, &1)) ==
               DownloadOptionBuilder.build_config_file_options_for(media_item)
    end
  end

  describe "build_output_path_for/1" do
    test "builds an output path for a media item", %{media_item: media_item} do
      path = DownloadOptionBuilder.build_output_path_for(media_item)

      assert path == "/tmp/test/media/%(title)S.%(ext)s"
    end

    test "builds an output path for a source", %{media_item: media_item} do
      path = DownloadOptionBuilder.build_output_path_for(media_item.source)

      assert path == "/tmp/test/media/%(title)S.%(ext)s"
    end

    test "puts a channel video in its playlist subfolder when playlist subfolders are on" do
      media_profile = media_profile_fixture(%{output_path_template: "{{ source_custom_name }}/{{ title }}.%(ext)s"})

      source =
        source_fixture(%{
          media_profile_id: media_profile.id,
          custom_name: "Channel",
          collection_type: :channel,
          playlist_subfolders: true
        })

      in_playlist = Repo.preload(media_item_fixture(source_id: source.id), source: :media_profile)
      no_playlist = Repo.preload(media_item_fixture(source_id: source.id), source: :media_profile)
      add_membership(source, in_playlist.media_id, "Tutorials: Part 1/2")

      assert DownloadOptionBuilder.build_output_path_for(in_playlist) ==
               "/tmp/test/media/Channel/Tutorials_ Part 1_2/%(title)S.%(ext)s"

      assert {:ok, opts} = DownloadOptionBuilder.build(in_playlist)
      assert {:output, "/tmp/test/media/Channel/Tutorials_ Part 1_2/%(title)S.%(ext)s"} in opts

      assert DownloadOptionBuilder.build_output_path_for(no_playlist) == "/tmp/test/media/Channel/%(title)S.%(ext)s"
      assert DownloadOptionBuilder.build_output_path_for(source) == "/tmp/test/media/Channel/%(title)S.%(ext)s"

      {:ok, source} = Sources.update_source(source, %{playlist_subfolders: false})
      in_playlist = %{in_playlist | source: Repo.preload(source, :media_profile)}

      assert DownloadOptionBuilder.build_output_path_for(in_playlist) == "/tmp/test/media/Channel/%(title)S.%(ext)s"
    end

    test "uses source's output override if present", %{media_item: media_item} do
      source = media_item.source
      {:ok, source} = Sources.update_source(source, %{output_path_template_override: "override.%(ext)s"})

      path = DownloadOptionBuilder.build_output_path_for(source)

      assert path == "/tmp/test/media/override.%(ext)s"
    end

    test "prepends the source download subdirectory when present", %{media_item: media_item} do
      source = media_item.source
      {:ok, source} = Sources.update_source(source, %{download_subdirectory: "Kids/Bluey"})

      path = DownloadOptionBuilder.build_output_path_for(source)

      assert path == "/tmp/test/media/Kids/Bluey/%(title)S.%(ext)s"
    end

    test "nests the output template under the source download subdirectory", %{media_item: media_item} do
      source = media_item.source

      {:ok, source} =
        Sources.update_source(source, %{
          download_subdirectory: "Kids",
          output_path_template_override: "Bluey/override.%(ext)s"
        })

      path = DownloadOptionBuilder.build_output_path_for(source)

      assert path == "/tmp/test/media/Kids/Bluey/override.%(ext)s"
    end
  end

  describe "build_quality_options_for/1" do
    test "builds quality options for a media item", %{media_item: media_item} do
      options = DownloadOptionBuilder.build_quality_options_for(media_item)

      assert {:format_sort, "res:1080,+codec:avc:m4a"} in options
      assert {:remux_video, "mp4"} in options
    end

    test "builds quality options for a source", %{media_item: media_item} do
      options = DownloadOptionBuilder.build_quality_options_for(media_item.source)

      assert {:format_sort, "res:1080,+codec:avc:m4a"} in options
      assert {:remux_video, "mp4"} in options
    end
  end

  defp update_source_attribute(media_item_with_preloads, attrs) do
    media_item_with_preloads.source
    |> Sources.change_source(attrs)
    |> Repo.update!()

    media_item_with_preloads
    |> Repo.reload()
    |> Repo.preload([source: :media_profile], force: true)
  end

  defp update_media_profile_attribute(media_item_with_preloads, attrs) do
    media_item_with_preloads.source.media_profile
    |> Profiles.change_media_profile(attrs)
    |> Repo.update()

    media_item_with_preloads
    |> Repo.reload()
    |> Repo.preload([source: :media_profile], force: true)
  end

  defp add_membership(source, media_id, title) do
    Repo.insert!(%Pinchflat.Sources.PlaylistMembership{
      source_id: source.id,
      media_id: media_id,
      playlist_id: "PL" <> String.duplicate("x", 32),
      playlist_title: title,
      position: 0,
      entry_index: 0
    })
  end
end
