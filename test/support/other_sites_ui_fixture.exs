unless Mix.env() == :test and System.get_env("OTHER_SITES_UI_FIXTURE") == "1" do
  raise "Use a disposable MIX_ENV=test container with OTHER_SITES_UI_FIXTURE=1"
end

defmodule Pinchflat.OtherSitesUiRunner do
  @moduledoc false

  def run(url, :inspect_url, _opts, _template, _runner_opts) do
    Process.sleep(800)

    if String.ends_with?(url, "/fail") do
      {:error, "Synthetic fetch failure", 1}
    else
      {:ok,
       Jason.encode!(%{
         id: "other-sites-ui",
         title: "A long example video title to check wrapping beside the site badge and download controls on a phone",
         extractor_key: "PeerTube",
         channel: "A creator with a long channel name for narrow screen testing",
         timestamp: if(String.ends_with?(url, "/missing-date"), do: nil, else: 1_796_139_785),
         duration: 357,
         thumbnail: "http://127.0.0.1:4015/images/logo-2024-03-20.png",
         formats: [%{format_id: "360p", height: 360}]
       })}
    end
  end
end

Application.put_env(:pinchflat, :yt_dlp_runner, Pinchflat.OtherSitesUiRunner)

Application.put_env(
  :pinchflat,
  PinchflatWeb.Endpoint,
  Keyword.merge(Application.fetch_env!(:pinchflat, PinchflatWeb.Endpoint),
    http: [ip: {0, 0, 0, 0}, port: 4002],
    check_origin: ["//localhost", "//127.0.0.1"],
    server: true
  )
)

Mix.Tasks.Ecto.Create.run(["--quiet"])
Mix.Tasks.Ecto.Migrate.run(["--quiet"])
{:ok, _} = Application.ensure_all_started(:pinchflat)

unless Pinchflat.Repo.aggregate(Pinchflat.Sources.Source, :count) == 0 and
         Pinchflat.Repo.aggregate(Pinchflat.Profiles.MediaProfile, :count) == 0 do
  raise "The fixture requires an empty disposable test database"
end

Pinchflat.TestingHelperMethods.create_platform_directories()
Pinchflat.Settings.set(onboarding: false)

Pinchflat.ProfilesFixtures.media_profile_fixture(%{
  name: "A media profile with a long name to check controls on narrow screens",
  download_source_images: false,
  download_thumbnail: false
})

IO.puts("OTHER_SITES_UI_READY")
Process.sleep(:infinity)
