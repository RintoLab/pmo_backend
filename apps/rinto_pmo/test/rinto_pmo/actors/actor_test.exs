defmodule RintoPMO.Actors.ActorTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Actors.Actor

  test "accepts both kinds without any runtime configuration" do
    for kind <- [:human, :ai] do
      changeset = Actor.changeset(%{kind: kind, name: "Participant", description: "Attribution"})
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :description) == "Attribution"
    end
  end

  test "ignores old runtime settings rather than writing them" do
    changeset =
      Actor.changeset(%{
        kind: :ai,
        name: "Architect",
        provider: "legacy",
        model: "legacy",
        system_prompt: "legacy"
      })

    assert changeset.valid?
    assert changeset.changes == %{kind: :ai, name: "Architect"}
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

  test "an existing actor can change metadata but not kind" do
    for {one, other} <- [human: :ai, ai: :human] do
      actor = build(:actor, kind: one)
      changeset = Actor.changeset(actor, %{kind: other, name: "Updated"})
      refute changeset.valid?
      assert "cannot change kind of actor" in errors_on(changeset, :kind)

      changeset = Actor.changeset(actor, %{kind: one, name: "Updated"})
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :name) == "Updated"
    end
  end

  test "only human avatars may be edited through actor changesets" do
    non_human = build(:actor, kind: :ai)
    changeset = Actor.changeset(non_human, %{avatar_url: "https://example.test/avatar.png"})

    refute changeset.valid?
    assert errors_on(changeset, :avatar_url) == ["can only be set for a human actor"]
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
