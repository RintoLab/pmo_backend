defmodule RintoPMO.Actors.ActorTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Actors.Actor

  test "accepts a human profile without runtime configuration" do
    changeset = Actor.changeset(%{kind: :human, name: "Participant", description: "Attribution"})

    assert changeset.valid?
    assert Ecto.Changeset.get_field(changeset, :source) == :human
    assert Ecto.Changeset.get_field(changeset, :description) == "Attribution"
  end

  test "ignores supplied source, default and old runtime fields" do
    changeset =
      Actor.changeset(%{
        kind: :human,
        source: :multica,
        default: true,
        name: "Owner",
        provider: "legacy",
        model: "legacy",
        system_prompt: "legacy"
      })

    assert changeset.valid?
    assert changeset.changes == %{kind: :human, name: "Owner"}
    assert Ecto.Changeset.get_field(changeset, :source) == :human
    refute Ecto.Changeset.get_field(changeset, :default)
  end

  test "requires kind, name and enabled and rejects invalid kinds" do
    for {field, attrs} <- [
          kind: %{name: "Actor"},
          name: %{kind: :human},
          enabled: %{kind: :human, name: "Actor", enabled: nil}
        ] do
      changeset = Actor.changeset(attrs)
      refute changeset.valid?
      assert "can't be blank" in errors_on(changeset, field)
    end

    changeset = Actor.changeset(%{kind: :service, name: "Actor"})
    refute changeset.valid?
    assert "is invalid" in errors_on(changeset, :kind)
  end

  test "the existing profile can change metadata but not kind" do
    profile = build(:human_profile)

    refute Actor.changeset(profile, %{kind: :agent, name: "Updated"}).valid?
    assert Actor.changeset(profile, %{kind: :human, name: "Updated"}).valid?
  end

  test "only human avatars may be edited through actor changesets" do
    changeset =
      Actor.changeset(build(:multica_agent), %{avatar_url: "https://example.test/avatar.png"})

    refute changeset.valid?
    assert errors_on(changeset, :kind) == ["only the human profile can be edited"]
  end

  test "is global and contains no project association, runtime configuration or credential" do
    fields = Actor.__schema__(:fields)

    for field <- [
          :project_id,
          :token,
          :password,
          :credential_id,
          :api_key,
          :provider,
          :model,
          :system_prompt
        ] do
      refute field in fields
    end
  end

  defp errors_on(changeset, field) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Map.get(field, [])
  end
end
