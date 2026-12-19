defmodule Pinchflat.Downloading.QualityOptionBuilder do
  @moduledoc """
  A standalone builder module for building quality-related options for yt-dlp to download media.

  Currently exclusively used in DownloadOptionBuilder since this logic is too complex to just
  place in the main module.

  Codec preferences come in three shapes:

    * empty - no application codec override; native defaults or custom scoped
      `-S` sorting decide
    * a single token - the legacy command, passed as `+codec:`/`+acodec:`
    * several tokens - ordered mode, where the application-owned yt-dlp plugin
      re-sorts formats and the generated `+codec:`/`+acodec:` keys are omitted so
      they cannot outrank the configured order
  """

  alias Pinchflat.Settings
  alias Pinchflat.Settings.CodecPreferences
  alias Pinchflat.Profiles.MediaProfile

  @app_plugin_dir "/opt/pinchflat-ngx/yt-dlp-app-plugins"
  @postprocessor "CodecOrder:when=pre_process"

  @doc """
  Returns the application-owned yt-dlp plugin directory.
  """
  def app_plugin_dir, do: Application.get_env(:pinchflat, :yt_dlp_app_plugin_dir, @app_plugin_dir)

  @doc """
  Returns the {video, audio} codec preferences for a media profile. A profile
  that sets its own list overrides the global setting for that stream.
  """
  def codec_preferences(media_profile \\ nil) do
    {
      profile_value(media_profile, :video_codec_preference) || Settings.get!(:video_codec_preference),
      profile_value(media_profile, :audio_codec_preference) || Settings.get!(:audio_codec_preference)
    }
  end

  defp profile_value(%MediaProfile{} = profile, field), do: Map.get(profile, field)
  defp profile_value(_profile, _field), do: nil

  @doc """
  Returns true when the preferences in effect for the profile (or the global
  settings without one) require the ordered-codec plugin.
  """
  def ordered_codecs_enabled?(media_profile \\ nil) do
    {video, audio} = codec_preferences(media_profile)
    CodecPreferences.plugin_required?(video, audio)
  end

  @doc """
  Returns :ok when the plugin can be used, or {:error, message} when ordered
  preferences are configured but the application-owned plugin is unavailable.

  Runs before a download so a missing plugin fails loudly with an actionable
  message instead of yt-dlp's raw KeyError traceback.
  """
  def preflight(media_profile \\ nil) do
    if ordered_codecs_enabled?(media_profile) do
      if plugin_available?() do
        :ok
      else
        {:error,
         "Ordered codec preferences are enabled but the bundled codec-order plugin is missing at " <>
           "#{app_plugin_dir()}. Rebuild or reinstall Pinchflat-ngx, or clear the ordered codec " <>
           "preferences in Settings or the media profile to fall back to a single codec."}
      end
    else
      :ok
    end
  end

  defp plugin_available? do
    if File.dir?(app_plugin_dir()) do
      app_plugin_dir()
      |> Path.join("**/yt_dlp_plugins/postprocessor/*.py")
      |> Path.wildcard()
      |> Enum.any?(fn path ->
        case File.read(path) do
          {:ok, content} -> String.contains?(content, "CodecOrderPP")
          _ -> false
        end
      end)
    else
      false
    end
  end

  @doc """
  Returns the quality-related options for yt-dlp, including codec ordering.

  The shape depends on the configured preferences: empty lists leave sorting to
  native defaults or custom scoped options, a single entry keeps the legacy
  `+codec:`/`+acodec:` command, and several entries switch to the ordered plugin.
  """
  def build(media_profile, opts \\ [])

  def build(%MediaProfile{preferred_resolution: :audio, media_container: container} = media_profile, _opts) do
    {_video_pref, audio_pref} = codec_preferences(media_profile)

    [
      :extract_audio,
      audio_format: container || "best",
      format: build_format_string(media_profile)
    ]
    |> put_audio_sort(audio_pref)
    |> append_audio_ordered_options(audio_pref)
  end

  def build(%MediaProfile{preferred_resolution: resolution_atom, media_container: container} = media_profile, _opts) do
    {video_pref, audio_pref} = codec_preferences(media_profile)
    {resolution_string, _} = resolution_atom |> Atom.to_string() |> Integer.parse()
    prefer_hdr = media_profile.prefer_hdr == true

    [
      # Since Plex doesn't support reading metadata from MKV
      remux_video: container || "mp4",
      format: build_format_string(media_profile)
    ]
    |> put_video_sort(resolution_string, video_pref, audio_pref, prefer_hdr)
    |> append_ordered_options(video_pref, audio_pref, prefer_hdr)
  end

  # Empty list: leave sorting untouched. Single entry: the legacy +acodec key.
  # Ordered: omit the key so the plugin's inserted ranks are authoritative.
  # Ordered audio lists emit no generated key at all: the plugin's inserted audio
  # rank must not be outranked by a stale `+acodec:` entry.
  defp put_audio_sort(opts, audio_pref) do
    case classify(audio_pref) do
      {:single, token} -> opts ++ [format_sort: "+acodec:#{token}"]
      _empty_or_ordered -> opts
    end
  end

  defp append_audio_ordered_options(opts, audio_pref) do
    if CodecPreferences.ordered?(audio_pref) do
      opts ++
        [
          {:plugin_dirs, app_plugin_dir()},
          {:use_postprocessor, "#{@postprocessor};audio=#{CodecPreferences.format(CodecPreferences.parse(audio_pref))}"}
        ]
    else
      opts
    end
  end

  defp put_video_sort(opts, resolution_string, video_pref, audio_pref, prefer_hdr) do
    video_shape = classify(video_pref)
    audio_shape = classify(audio_pref)
    hdr_prefix = if prefer_hdr, do: "hdr,", else: ""

    sort =
      cond do
        video_shape == :empty and audio_shape == :empty ->
          if prefer_hdr, do: "res:#{resolution_string},hdr", else: nil

        ordered?(video_shape) or ordered?(audio_shape) ->
          # Drop generated codec keys entirely: the plugin owns codec ranking and
          # res: keeps its existing resolution-first meaning.
          if prefer_hdr, do: "res:#{resolution_string},hdr", else: "res:#{resolution_string}"

        video_shape == :empty ->
          {:single, audio_token} = audio_shape
          "res:#{resolution_string},#{hdr_prefix}+acodec:#{audio_token}"

        audio_shape == :empty ->
          {:single, video_token} = video_shape
          "res:#{resolution_string},#{hdr_prefix}+vcodec:#{video_token}"

        true ->
          {:single, video_token} = video_shape
          {:single, audio_token} = audio_shape
          "res:#{resolution_string},#{hdr_prefix}+codec:#{video_token}:#{audio_token}"
      end

    if sort, do: opts ++ [format_sort: sort], else: opts
  end

  defp append_ordered_options(opts, video_pref, audio_pref, prefer_hdr) do
    if CodecPreferences.plugin_required?(video_pref, audio_pref) do
      opts ++
        [
          {:plugin_dirs, app_plugin_dir()},
          {:use_postprocessor, postprocessor_arg(video_pref, audio_pref, prefer_hdr)}
        ]
    else
      opts
    end
  end

  defp postprocessor_arg(video_pref, audio_pref, prefer_hdr) do
    parts = [@postprocessor]
    video_tokens = CodecPreferences.parse(video_pref)
    audio_tokens = CodecPreferences.parse(audio_pref)

    parts =
      if video_tokens != [],
        do: parts ++ ["video=#{CodecPreferences.format(video_tokens)}"],
        else: parts

    parts =
      if audio_tokens != [],
        do: parts ++ ["audio=#{CodecPreferences.format(audio_tokens)}"],
        else: parts

    parts = if prefer_hdr, do: parts ++ ["hdr=1"], else: parts

    Enum.join(parts, ";")
  end

  defp classify(value) do
    case CodecPreferences.parse(value) do
      [] -> :empty
      [token] -> {:single, token}
      tokens -> {:ordered, tokens}
    end
  end

  defp ordered?({:ordered, _tokens}), do: true
  defp ordered?(_shape), do: false

  defp build_format_string(%MediaProfile{preferred_resolution: :audio, audio_track: audio_track} = media_profile) do
    filter = super_resolution_filter(media_profile)

    if audio_track do
      "bestaudio[#{build_format_modifier(audio_track)}]#{filter}/bestaudio#{filter}/best#{filter}"
    else
      "bestaudio#{filter}/best#{filter}"
    end
  end

  defp build_format_string(%MediaProfile{audio_track: audio_track} = media_profile) do
    filter = super_resolution_filter(media_profile)

    if audio_track do
      "bestvideo#{filter}+bestaudio[#{build_format_modifier(audio_track)}]#{filter}/" <>
        "bestvideo*#{filter}+bestaudio#{filter}/best#{filter}"
    else
      "bestvideo*#{filter}+bestaudio#{filter}/best#{filter}"
    end
  end

  defp super_resolution_filter(%MediaProfile{ignore_youtube_super_resolution: true}) do
    "[format_note!*=?AI-upscaled]"
  end

  defp super_resolution_filter(%MediaProfile{}), do: ""

  # Reminder to self: this conflicts with `--extractor-args "youtube:lang=<LANG>"`
  # since that will translate the format_notes as well, which means they may not match.
  # At least that's what happens now - worth a re-check if I have to come back to this
  defp build_format_modifier("original"), do: "format_note*=original"
  defp build_format_modifier("default"), do: "format_note*='(default)'"
  # This uses the carat to anchor the language to the beginning of the string
  # since that's what's needed to match `en` to `en-US` and `en-GB`, etc. The user
  # can always specify the full language code if they want.
  defp build_format_modifier(language_code), do: "language^=#{language_code}"
end
