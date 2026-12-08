defmodule RintoPMO.SetupTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Actors
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Setup

  describe "ensure_human/1" do
    test "creates the human with the name it is given" do
      assert {:created, %Actor{kind: :human, name: "Kenton"}} = Setup.ensure_human("Kenton")
    end

    test "names them after the account running the server when told nobody" do
      assert {:created, %Actor{name: name}} = Setup.ensure_human(nil)
      assert name == Setup.default_name()
    end

    test "adopts a human that is already there" do
      {:ok, existing} = Actors.create_actor(%{kind: :human, name: "Already Here"})

      assert {:present, %Actor{id: id}} = Setup.ensure_human("Ignored")
      assert id == existing.id
      assert length(Actors.list_actors()) == 1
    end

    test "does not treat old human rows as another profile" do
      legacy = insert(:actor, kind: :human)
      {:ok, owner} = Actors.create_actor(%{kind: :human, name: "Owner"})

      assert {:present, ^owner} = Setup.ensure_human(nil)
      assert [^owner] = Actors.list_actors()
      assert Repo.get!(Actor, legacy.id) == legacy
    end

    test "an AI is not somebody to answer as" do
      insert(:actor, kind: :ai, name: "Architect")

      assert {:created, %Actor{kind: :human}} = Setup.ensure_human("Kenton")
    end
  end

  # Both `mix rinto.actors.setup_human` and `RintoPMO.Release.setup_human/1`
  # print through this. Two entry points wording the same outcome differently
  # is how one of them ends up lying.
  describe "describe/1" do
    test "says what happened to the human" do
      created = Setup.ensure_human("Kenton")

      assert Setup.describe(created) =~ "created human actor Kenton"
      assert Setup.describe(Setup.ensure_human(nil)) =~ "is already there"
    end
  end
end
