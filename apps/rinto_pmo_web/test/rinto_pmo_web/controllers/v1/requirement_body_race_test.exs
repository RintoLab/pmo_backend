defmodule RintoPMOWeb.V1.RequirementBodyRaceTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import RintoPMO.Factory, only: [insert: 1, insert: 2, create_requirement_fixture: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.{Actors, Repo, Requirements}
  alias RintoPMO.Documents.{Document, DocumentRevision, RevisionEvent}
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.MCPCredentials.Credential
  alias RintoPMO.Requirements.{Lifecycle, Requirement, StatusEntry}
  alias RintoPMOWeb.MCP.Servers.All
  alias RintoPMOWeb.MCPHelpers

  @template "resource_template:rinto://requirement/{id}"
  @update "tool:requirement_update"

  test "two independent connections editing one base serialize, with mixed priority losing atomically" do
    supervisor = start_supervised!(Task.Supervisor)

    {owner, req} =
      db(fn ->
        actor = insert(:human_profile)

        {:ok, req} =
          create_requirement_fixture(%{title: "Initial", description: "Original description"})

        {actor, req}
      end)

    on_exit(fn -> db(fn -> cleanup(owner, req) end) end)

    caller = {:web, owner.id, Actors.actor_token_generation()}
    parent = self()
    id = req.id
    base = req.body_revision_id

    {:ok, contender} =
      db(fn ->
        Repo.transact(fn ->
          Lifecycle.lock_tree()
          holder = pid()

          task =
            Task.Supervisor.async_nolink(supervisor, fn ->
              db(fn ->
                send(parent, {:waiting, pid()})

                Requirements.update_requirement(caller, id, %{
                  "description" => "Losing text",
                  "priority" => 5,
                  "base_body_revision_id" => base
                })
              end)
            end)

          assert_receive {:waiting, waiter}, 3_000
          wait_lock(holder, waiter, System.monotonic_time(:millisecond) + 3_000)

          assert {:ok, {winner, %{result: "updated"}}} =
                   Requirements.update_requirement(caller, id, %{
                     "title" => "Winner",
                     "base_body_revision_id" => base
                   })

          assert winner.body_revision_id != base
          {:ok, task}
        end)
      end)

    assert {:error, :stale_requirement_body} = Task.await(contender, 5_000)

    db(fn ->
      assert %{
               title: "Winner",
               description: "Original description",
               priority: 3,
               status_sequence: 1
             } = Requirements.get_requirement!(id)

      assert Repo.aggregate(
               from(v in DocumentRevision, where: v.document_id == ^req.document_id),
               :count
             ) == 2
    end)
  end

  test "with a request already authenticated, removing only the original template grant wins before any legacy edit or event" do
    supervisor = start_supervised!(Task.Supervisor)

    {owner, agent, req, credential, token} =
      db(fn ->
        owner = insert(:human_profile)
        agent = insert(:multica_agent)
        req = insert(:requirement, title: "Original", description: "Legacy text")
        {:ok, credential, token} = MCPHelpers.issue(owner, agent.id, [@update, @template])
        {:ok, _other, _} = MCPHelpers.issue(owner, agent.id, [@update, @template])
        {owner, agent, req, credential, token}
      end)

    on_exit(fn ->
      db(fn ->
        Repo.delete_all(from(c in Credential, where: c.actor_id == ^agent.id))
        Repo.delete!(agent)
        cleanup(owner, req)
      end)
    end)

    parent = self()

    args = %{
      "id" => req.id,
      "description" => "Must not be saved",
      "expected_legacy_body" => %{"title" => req.title, "description" => req.description}
    }

    {:ok, contender} =
      db(fn ->
        Repo.transact(fn ->
          Repo.one!(
            from(c in Credential, where: c.id == ^credential.id, lock: "FOR UPDATE", select: c.id)
          )

          holder = pid()

          task =
            Task.Supervisor.async_nolink(supervisor, fn ->
              db(fn ->
                send(parent, {:waiting, pid()})

                MCPHelpers.call(All, "requirement-update", args, %{
                  "authorization" => "Bearer " <> token
                })
              end)
            end)

          assert_receive {:waiting, waiter}, 3_000
          wait_lock(holder, waiter, System.monotonic_time(:millisecond) + 3_000)

          assert {1, nil} =
                   Repo.update_all(from(c in Credential, where: c.id == ^credential.id),
                     set: [capability_keys: [@update]],
                     inc: [grant_revision: 1]
                   )

          {:ok, task}
        end)
      end)

    assert MCPHelpers.refusal!(Task.await(contender, 5_000)) =~ "403 (forbidden)"

    db(fn ->
      assert Repo.reload!(req).description == "Legacy text"

      refute Repo.exists?(
               from(e in Receipt, where: fragment("?->>'requirement_id'", e.payload) == ^req.id)
             )
    end)
  end

  defp cleanup(owner, req) do
    {_, jobs} =
      Repo.delete_all(
        from(e in Receipt,
          where: fragment("?->>'requirement_id'", e.payload) == ^req.id,
          select: e.job_id
        )
      )

    Repo.delete_all(from(j in Oban.Job, where: j.id in ^jobs))
    Repo.delete_all(from(e in StatusEntry, where: e.requirement_id == ^req.id))
    Repo.delete!(Repo.get!(Requirement, req.id))

    if req.document_id do
      id = req.document_id
      rids = Repo.all(from(v in DocumentRevision, where: v.document_id == ^id, select: v.id))
      Repo.delete_all(from(j in Oban.Job, where: fragment("?->>'revision_id'", j.args) in ^rids))
      Repo.delete_all(from(e in RevisionEvent, where: e.document_id == ^id))
      Repo.delete!(Repo.get!(Document, id))
    end

    Repo.delete!(owner)
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
  defp pid, do: Repo.query!("SELECT pg_backend_pid()").rows |> hd() |> hd()

  defp wait_lock(holder, waiter, deadline) do
    if Repo.query!("SELECT $1::integer = ANY(pg_blocking_pids($2::integer))", [holder, waiter]).rows ==
         [[false]] do
      assert System.monotonic_time(:millisecond) < deadline,
             "contender never waited on the test transaction"

      wait_lock(holder, waiter, deadline)
    end
  end
end
