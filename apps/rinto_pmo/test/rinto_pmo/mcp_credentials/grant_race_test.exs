defmodule RintoPMO.MCPCredentials.GrantRaceTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.{MCPCredentials, Repo}
  alias RintoPMO.MCPCredentials.{Credential, GrantChange, Grants}

  setup do
    manager = db(fn -> insert(:human_profile) end)
    agent = db(fn -> insert(:multica_agent) end)

    on_exit(fn ->
      db(fn ->
        Repo.delete_all(from c in GrantChange, where: c.actor_id == ^agent.id)
        Repo.delete_all(from c in Credential, where: c.actor_id == ^agent.id)
        Repo.delete!(agent)
        Repo.delete!(manager)
      end)
    end)

    catalog = Grants.catalog([%{key: "tool:document-show", kind: "tool", name: "document-show"}])

    request = %{
      intent: "issue",
      legacy: false,
      actor_id: agent.id,
      catalog_version: catalog.metadata.catalog_version,
      capability_keys: []
    }

    {:ok, row, _} = db(fn -> MCPCredentials.issue(manager, request, catalog) end)
    base = Grants.project(row, catalog)

    payload =
      Map.merge(request, %{
        intent: "replace",
        capability_keys: ["tool:document-show"],
        grant_revision: "1",
        baseline: base.baseline
      })

    patch = fn -> MCPCredentials.replace_capabilities(manager, row.id, payload, catalog) end
    %{id: row.id, agent: agent, manager: manager, patch: patch}
  end

  test "two edits with identical targets cannot both consume revision one", %{
    patch: patch,
    id: id
  } do
    assert {:error, :grant_conflict} = race(patch, patch)
    assert db(fn -> Repo.get!(Credential, id).grant_revision end) == 2
    assert db(fn -> Repo.aggregate(GrantChange, :count) end) == 2
  end

  test "revocation wins while a writer waits for the row", %{
    manager: manager,
    patch: patch,
    id: id
  } do
    assert {:error, :grant_target_unavailable} =
             race(fn -> MCPCredentials.revoke(manager, id) end, patch)

    assert %Credential{digest: nil, grant_revision: 1, capability_keys: []} =
             db(fn -> Repo.get!(Credential, id) end)
  end

  test "recipient availability is checked under the actor lock", %{
    patch: patch,
    agent: agent,
    id: id
  } do
    archive = fn ->
      Repo.update(Ecto.Changeset.change(agent, enabled: false, archived_at: DateTime.utc_now()))
    end

    assert {:error, :grant_target_unavailable} = race(archive, patch)
    assert db(fn -> Repo.get!(Credential, id).grant_revision end) == 1
  end

  test "an audit conflict rolls back the grant mutation", %{patch: patch, id: id} do
    db(fn ->
      previous = Repo.get_by!(GrantChange, credential_id: id, grant_revision: 1)
      Repo.insert!(%{previous | grant_revision: 2})
      assert_raise Ecto.ConstraintError, patch
      assert %Credential{grant_revision: 1, capability_keys: []} = Repo.get!(Credential, id)
    end)
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp race(first, second) do
    parent = self()

    {:ok, task} =
      db(fn ->
        Repo.transact(fn ->
          result = first.()
          assert result == :ok or match?({:ok, _}, result)
          task = contender(parent, second)
          assert_receive {:backend, pid}, 2_000
          assert blocked?(pid, System.monotonic_time(:millisecond) + 2_000)
          {:ok, task}
        end)
      end)

    Task.await(task)
  end

  defp contender(parent, second), do: Task.async(fn -> compete(parent, second) end)

  defp compete(parent, second) do
    db(fn ->
      %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
      send(parent, {:backend, pid})
      second.()
    end)
  end

  defp blocked?(pid, deadline) do
    case Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]) do
      %{rows: [[true]]} -> true
      _ -> System.monotonic_time(:millisecond) < deadline and blocked?(pid, deadline)
    end
  end
end
