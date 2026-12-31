defmodule RintoPMOWeb.V1.RequirementBodyRaceTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import RintoPMO.Factory, only: [insert: 1, insert: 2, create_requirement_fixture: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.{Actors, MCPCredentials, Repo, Requirements}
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

  test "with a request already authenticated, removing the update grant wins before any edit or event" do
    supervisor = start_supervised!(Task.Supervisor)

    {owner, agent, req, base_rev, credential, token} =
      db(fn ->
        owner = insert(:human_profile)
        agent = insert(:multica_agent)
        req = insert(:requirement, title: "Original", description: "Dedicated text")
        base_rev = RintoPMO.Requirements.get_requirement!(req.id).body_revision_id
        {:ok, credential, token} = MCPHelpers.issue(owner, agent.id, [@update, @template])
        {:ok, _other, _} = MCPHelpers.issue(owner, agent.id, [@update, @template])
        {owner, agent, req, base_rev, credential, token}
      end)

    on_exit(fn ->
      db(fn ->
        Repo.delete_all(from(c in Credential, where: c.actor_id == ^agent.id))
        cleanup(owner, req)
        Repo.delete!(agent)
      end)
    end)

    parent = self()

    args = %{
      "id" => req.id,
      "description" => "Must not be saved",
      "base_body_revision_id" => base_rev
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
                     set: [capability_keys: [@template]],
                     inc: [grant_revision: 1]
                   )

          {:ok, task}
        end)
      end)

    assert MCPHelpers.refusal!(Task.await(contender, 5_000)) =~ "403 (forbidden)"

    db(fn ->
      assert RintoPMO.Requirements.get_requirement!(req.id).description == "Dedicated text"

      refute Repo.exists?(
               from(e in Receipt, where: fragment("?->>'requirement_id'", e.payload) == ^req.id)
             )
    end)
  end

  test "a committed requirement edit returns only committed after its original MCP credential is revoked" do
    fixture = dedicated_fixture()
    {task, ref, pid} = committed_writer(fixture)

    db(fn ->
      snapshot = Requirements.get_requirement!(fixture.req.id)
      assert snapshot.title == "Committed R2"
      refute snapshot.body_revision_id == fixture.req.body_revision_id
      assert :ok = MCPCredentials.revoke(fixture.owner, fixture.credential.id)
    end)

    send(pid, {ref, :resume})
    assert {:ok, %{"result" => "committed"}} == Task.await(task, 5_000)
    db(fn -> assert counts(fixture.req) == {2, 1} end)
  end

  test "another writer commits R3 after R2 commits but before its MCP response" do
    fixture = dedicated_fixture()
    {task, ref, pid} = committed_writer(fixture)
    caller = {:web, fixture.owner.id, Actors.actor_token_generation()}

    {r2, r3} =
      db(fn ->
        snapshot = Requirements.get_requirement!(fixture.req.id)
        assert snapshot.title == "Committed R2"
        r2 = snapshot.body_revision_id

        assert {:ok, {current, %{result: "updated"}}} =
                 Requirements.update_requirement(caller, fixture.req.id, %{
                   "description" => "Later R3 description",
                   "base_body_revision_id" => r2
                 })

        {r2, current.body_revision_id}
      end)

    refute r2 == r3
    send(pid, {ref, :resume})

    assert {:ok,
            %{
              "id" => fixture.req.id,
              "result" => "updated",
              "body_revision_id" => r2,
              "content_document_id" => fixture.req.document_id
            }} ==
             Task.await(task, 5_000)

    db(fn -> assert counts(fixture.req) == {3, 2} end)
  end

  defp dedicated_fixture do
    fixture =
      db(fn ->
        owner = insert(:human_profile)
        agent = insert(:multica_agent)

        {:ok, req} =
          create_requirement_fixture(%{title: "Initial", description: "R1 description"})

        {:ok, credential, token} = MCPHelpers.issue(owner, agent.id, [@update, @template])
        %{owner: owner, agent: agent, req: req, credential: credential, token: token}
      end)

    on_exit(fn ->
      db(fn ->
        Repo.delete_all(from(c in Credential, where: c.actor_id == ^fixture.agent.id))
        cleanup(fixture.owner, fixture.req)
        Repo.delete!(fixture.agent)
      end)
    end)

    fixture
  end

  defp committed_writer(fixture) do
    supervisor = start_supervised!(Task.Supervisor)
    parent = self()
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        Repo.config()[:telemetry_prefix] ++ [:query],
        &__MODULE__.commit_barrier/4,
        {parent, ref}
      )

    on_exit(fn -> :telemetry.detach(ref) end)

    writer =
      Task.Supervisor.async_nolink(supervisor, fn ->
        db(fn ->
          MCPHelpers.call(
            All,
            "requirement-update",
            %{
              "id" => fixture.req.id,
              "title" => "Committed R2",
              "base_body_revision_id" => fixture.req.body_revision_id
            },
            %{"authorization" => "Bearer " <> fixture.token}
          )
        end)
      end)

    assert_receive {^ref, :committed, pid}, 5_000
    :ok = :telemetry.detach(ref)
    {writer, ref, pid}
  end

  # FastestMCP runs the tool in a worker. Arm the worker that actually
  # inserted the revision, not the process waiting for its tool response.
  def commit_barrier(
        _event,
        _measurements,
        %{query: "INSERT INTO \"document_revisions\"" <> _},
        {_parent, ref}
      ) do
    Process.put(ref, true)
  end

  def commit_barrier(_event, _measurements, %{query: "commit"}, {parent, ref}) do
    if Process.delete(ref) do
      send(parent, {ref, :committed, self()})

      receive do
        {^ref, :resume} -> :ok
      after
        5_000 -> raise "test did not release requirement commit barrier"
      end
    end
  end

  def commit_barrier(_, _, _, _), do: :ok

  defp counts(req) do
    versions =
      Repo.aggregate(
        from(v in DocumentRevision, where: v.document_id == ^req.document_id),
        :count
      )

    updates =
      Repo.aggregate(
        from(e in Receipt,
          where:
            e.type == "requirement.updated" and
              fragment("?->>'requirement_id'", e.payload) == ^req.id
        ),
        :count
      )

    {versions, updates}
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
