defmodule Pinchflat.Sources.OutputTemplateSuggestions do
  @moduledoc """
  Output path templates already in use, offered when editing a source's
  template overrides so a layout used once can be picked again.
  """

  import Ecto.Query, warn: false

  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source
  alias Pinchflat.Profiles.MediaProfile

  @limit 50

  @doc """
  Lists the distinct templates set on sources (primary and Shorts overrides)
  and media profiles, most used first. Sources and profiles marked for
  deletion are left out. `used_by` names where each template is set.

  Returns [%{template: String.t(), used_by: [String.t()]}]
  """
  def list do
    source_uses =
      from(s in Source,
        where: is_nil(s.marked_for_deletion_at),
        select: {s.custom_name, s.output_path_template_override, s.output_path_template_shorts_override}
      )
      |> Repo.all()
      |> uses("Source")

    profile_uses =
      from(p in MediaProfile,
        where: is_nil(p.marked_for_deletion_at),
        select: {p.name, p.output_path_template, p.output_path_template_shorts}
      )
      |> Repo.all()
      |> uses("Profile")

    (profile_uses ++ source_uses)
    |> Enum.group_by(fn {template, _} -> template end, fn {_, user} -> user end)
    |> Enum.map(fn {template, used_by} -> %{template: template, used_by: Enum.uniq(used_by)} end)
    |> Enum.sort_by(&{-length(&1.used_by), &1.template})
    |> Enum.take(@limit)
  end

  defp uses(rows, kind) do
    for {name, primary, shorts} <- rows,
        template <- [primary, shorts],
        is_binary(template),
        trimmed = String.trim(template),
        trimmed != "" do
      {trimmed, "#{kind}: #{name}"}
    end
  end
end
