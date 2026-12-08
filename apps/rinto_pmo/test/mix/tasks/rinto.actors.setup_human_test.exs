defmodule Mix.Tasks.Rinto.Actors.SetupHumanTest do
  # Not async: the task writes to `Mix.shell()`, which is global.
  use RintoPMO.DataCase, async: false

  alias Mix.Tasks.Rinto.Actors.SetupHuman
  alias RintoPMO.Actors
  alias RintoPMO.Actors.Actor

  setup do
    previous = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(previous) end)
    :ok
  end

  test "creates the human actor" do
    run(["--name", "Kenton"])

    assert {:ok, human} = Actors.get_unique_human()
    assert human.name == "Kenton"
  end

  # The token is agreed in advance and configured on both ends, so this task
  # has none to invent and none to print.
  test "issues nothing and prints no token" do
    run(["--name", "Kenton"])

    refute output() =~ Actors.configured_token()
  end

  test "says where the token comes from when the server has none" do
    previous = Application.get_env(:rinto_pmo, Actors)
    Application.put_env(:rinto_pmo, Actors, token: nil)
    on_exit(fn -> Application.put_env(:rinto_pmo, Actors, previous) end)

    run([])

    assert output() =~ "RINTO_TOKEN"
  end

  test "running it again changes nothing" do
    run([])
    {:ok, first} = Actors.get_unique_human()
    before = actor_ids()

    run([])

    assert {:ok, again} = Actors.get_unique_human()
    assert again.id == first.id
    assert actor_ids() == before
  end

  test "does not create a local AI or any other actor" do
    run([])

    assert [%Actor{source: :human, kind: :human}] = Repo.all(Actor)
    refute output() =~ "default assistant"
  end

  test "adopts a human that is already there" do
    {:ok, existing} = Actors.create_actor(%{kind: :human, name: "Already Here"})

    run([])

    assert {:ok, adopted} = Actors.get_unique_human()
    assert adopted.id == existing.id
  end

  defp actor_ids, do: Actors.list_actors() |> Enum.map(& &1.id) |> Enum.sort()

  # `Mix.Task.run("app.start")` is a no-op under the test runner, so calling
  # `run/1` twice would otherwise be skipped as already-run.
  defp run(argv) do
    Mix.Task.reenable("rinto.actors.setup_human")
    SetupHuman.run(argv)
  end

  defp output do
    receive do
      {:mix_shell, :info, [message]} -> message <> output()
    after
      0 -> ""
    end
  end
end
