defmodule Pinchflat.Sources.SourceRegexValidationTest do
  use ExUnit.Case, async: false

  @moduletag :postgres_only

  alias Ecto.Adapters.SQL.Sandbox
  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source

  test "validates source regexes outside a database transaction" do
    Sandbox.unboxed_run(Repo, fn ->
      refute Repo.in_transaction?()
      source = %Source{original_url: "https://www.youtube.com/@example", media_profile_id: 1}

      assert %{valid?: true} =
               Source.changeset(source, %{title_filter_regex: "^Workshop", description_filter_regex: "#cycling"})

      assert %{errors: [description_filter_regex: {"is invalid", []}]} =
               Source.changeset(source, %{description_filter_regex: "["})
    end)
  end

  test "rejects an invalid regex without aborting the enclosing transaction" do
    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, :validated} =
               Repo.transaction(fn ->
                 source = %Source{original_url: "https://www.youtube.com/@example", media_profile_id: 1}

                 assert %{errors: [description_filter_regex: {"is invalid", []}]} =
                          Source.changeset(source, %{description_filter_regex: "["})

                 assert %{valid?: true} =
                          Source.changeset(source, %{description_filter_regex: "#cycling"})

                 :validated
               end)
    end)
  end
end
