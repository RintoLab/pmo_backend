defmodule RintoPMO.ActorsTest do
  # Not async: the configured token is application configuration, which is
  # global, and these tests change it.
  use RintoPMO.DataCase, async: false

  alias RintoPMO.Actors
  alias RintoPMO.Actors.Actor

  describe "actors" do
    test "creates and fetches an actor" do
      assert {:ok, %Actor{} = actor} =
               Actors.create_actor(%{kind: :human, name: "Human", description: "User"})

      assert String.at(actor.id, 14) == "7"
      assert Actors.get_actor!(actor.id) == actor
      assert actor in Actors.list_actors()
    end

    test "lists only directory actors, leaving legacy rows intact" do
      owner = insert(:human_profile)
      agent = insert(:multica_agent)
      legacy = insert(:actor, kind: :ai, default: true)

      assert MapSet.new(Actors.list_actors()) == MapSet.new([owner, agent])
      assert {:ok, ^owner} = Actors.get_unique_human()
      assert_raise Ecto.NoResultsError, fn -> Actors.get_actor!(legacy.id) end
      assert Repo.get!(Actor, legacy.id) == legacy
    end

    test "the database allows only one human profile" do
      owner = insert(:human_profile)
      assert {:error, changeset} = Actors.create_actor(%{kind: :human, name: "Second"})
      assert errors_on(changeset).kind == ["human actor already exists"]
      assert [^owner] = Actors.list_actors()
    end

    test "cannot create an agent or legacy AI through the ordinary create path" do
      for kind <- [:agent, :ai] do
        assert {:error, changeset} = Actors.create_actor(%{kind: kind, name: "Impostor"})
        assert errors_on(changeset).kind != []
      end
    end

    test "cannot edit synchronized metadata" do
      agent = insert(:multica_agent)
      assert {:error, _} = Actors.update_actor(agent, %{name: "Impostor", enabled: false})
      assert Actors.get_actor!(agent.id) == agent
    end
  end

  describe "authentication" do
    setup do
      configure_token("the-configured-token")
    end

    test "answers with the person this installation belongs to" do
      {:ok, human} = Actors.create_actor(%{kind: :human, name: "User"})

      assert {:ok, found} = Actors.authenticate("the-configured-token")
      assert found.id == human.id
    end

    test "refuses a token that is not the configured one" do
      {:ok, _human} = Actors.create_actor(%{kind: :human, name: "User"})

      assert Actors.authenticate("the-configured-toke") == {:error, :unauthorized}
      assert Actors.authenticate("the-configured-tokens") == {:error, :unauthorized}
      assert Actors.authenticate("") == {:error, :unauthorized}
      assert Actors.authenticate(nil) == {:error, :unauthorized}
      assert Actors.authenticate(42) == {:error, :unauthorized}
    end

    # A server with nothing to compare against is not a server with an open
    # door. It is told apart from a wrong token so that the operator who forgot
    # the variable is not sent looking for a client bug.
    test "refuses everything when the server was given no token" do
      {:ok, _human} = Actors.create_actor(%{kind: :human, name: "User"})
      configure_token(nil)

      assert Actors.authenticate("the-configured-token") == {:error, :token_not_configured}
      assert Actors.authenticate(nil) == {:error, :token_not_configured}
    end

    test "treats a blank configured token as none at all" do
      {:ok, _human} = Actors.create_actor(%{kind: :human, name: "User"})
      configure_token("   ")

      assert Actors.authenticate("   ") == {:error, :token_not_configured}
    end

    # The token says a request may be answered; it does not say who by, and
    # without a human there is nobody to attribute the write to.
    test "reports a database with no human profile" do
      insert(:multica_agent)
      assert {:error, :human_actor_not_found} = Actors.get_unique_human()

      assert Actors.authenticate("the-configured-token") == {:error, :human_actor_missing}
    end

    test "an agent is never who a request is answered as" do
      insert(:multica_agent)
      {:ok, human} = Actors.create_actor(%{kind: :human, name: "User"})

      assert {:ok, found} = Actors.authenticate("the-configured-token")
      assert found.id == human.id
    end
  end

  describe "configured_token/0" do
    test "is what the server was configured with" do
      configure_token("  padded  ")

      assert Actors.configured_token() == "padded"
    end

    test "is nothing when the server was configured with nothing" do
      configure_token(nil)

      assert is_nil(Actors.configured_token())
    end
  end

  defp configure_token(token) do
    previous = Application.get_env(:rinto_pmo, Actors)

    Application.put_env(:rinto_pmo, Actors, token: token)
    on_exit(fn -> Application.put_env(:rinto_pmo, Actors, previous) end)

    :ok
  end
end
