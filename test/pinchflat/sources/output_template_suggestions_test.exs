defmodule Pinchflat.Sources.OutputTemplateSuggestionsTest do
  use Pinchflat.DataCase

  import Pinchflat.ProfilesFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Sources.OutputTemplateSuggestions

  @episodes "/TV/My Show/Season {{ title_episode_season }}/S{{ title_episode_season }}E{{ title_episode }} - {{ title }}.{{ ext }}"
  @shorts "/Shorts/{{ title }}.{{ ext }}"

  test "lists profile templates and source overrides with where each is used" do
    profile = media_profile_fixture(name: "TV", output_path_template: "/{{ title }}.{{ ext }}")

    source_fixture(
      custom_name: "Show A",
      media_profile_id: profile.id,
      output_path_template_override: @episodes,
      output_path_template_shorts_override: @shorts
    )

    source_fixture(custom_name: "Show B", media_profile_id: profile.id, output_path_template_override: " #{@episodes}")

    suggestions = OutputTemplateSuggestions.list()

    assert %{template: @episodes, used_by: ["Source: Show A", "Source: Show B"]} =
             Enum.find(suggestions, &(&1.template == @episodes))

    assert %{used_by: ["Source: Show A"]} = Enum.find(suggestions, &(&1.template == @shorts))
    assert %{used_by: ["Profile: TV"]} = Enum.find(suggestions, &(&1.template == "/{{ title }}.{{ ext }}"))
    # the most used template comes first, and each template appears once
    assert hd(suggestions).template == @episodes
    assert length(Enum.uniq_by(suggestions, & &1.template)) == length(suggestions)
  end

  test "leaves out blank overrides and sources or profiles marked for deletion" do
    gone_profile = media_profile_fixture(name: "Gone", output_path_template: "/gone/{{ title }}.{{ ext }}")
    Repo.update!(Ecto.Changeset.change(gone_profile, marked_for_deletion_at: DateTime.utc_now(:second)))

    gone = source_fixture(output_path_template_override: "/old/{{ title }}.{{ ext }}")
    Repo.update!(Ecto.Changeset.change(gone, marked_for_deletion_at: DateTime.utc_now(:second)))
    source_fixture(output_path_template_override: nil, output_path_template_shorts_override: nil)

    templates = Enum.map(OutputTemplateSuggestions.list(), & &1.template)

    refute "/gone/{{ title }}.{{ ext }}" in templates
    refute "/old/{{ title }}.{{ ext }}" in templates
    refute "" in templates
  end
end
