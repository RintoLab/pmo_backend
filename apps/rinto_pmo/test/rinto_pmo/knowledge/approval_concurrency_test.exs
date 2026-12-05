defmodule RintoPMO.Knowledge.ApprovalConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Change, Fact, FactRevision, Facts, Habits}
  alias RintoPMO.Repo

  test "two independent DB transactions approve the same generation only once" do
    request_id = UUIDv7.generate()

    {agent, id, revision_id} =
      db(fn ->
        agent = insert(:multica_agent)

        assert {:ok, %{"habit_id" => id, "pending_revision_id" => revision_id}} =
                 Habits.register(
                   %{statement: "One candidate", request_id: request_id},
                   %{actor_id: agent.id, channel: "mcp"}
                 )

        {agent, id, revision_id}
      end)

    receipts = from(r in Receipt, where: fragment("?->>'resource_id' = ?", r.payload, ^id))
    on_exit(fn -> cleanup_revision(agent, id, revision_id, request_id, receipts) end)

    approval = %{id: id, revision_id: revision_id, expected_current_revision_id: nil}

    results =
      ["mcp", "http_api"]
      |> Task.async_stream(fn channel ->
        db(fn -> Habits.confirm(approval, %{actor_id: agent.id, channel: channel}) end)
      end)
      |> Enum.map(fn {:ok, {:ok, result}} -> result end)

    assert [
             %{status: "already_confirmed", confirmed_at: at},
             %{status: "confirmed", confirmed_at: at}
           ] =
             Enum.sort_by(results, & &1.status)

    db(fn ->
      assert [%{type: "habit.updated", payload: %{"change" => "confirmed"}, job_id: job}] =
               Repo.all(from r in receipts, where: r.type == "habit.updated")

      assert Repo.get!(Oban.Job, job)

      assert [%{action: "confirmed", operator_id: confirmer}, %{action: "created"}] =
               Change.list(:habit, id)

      assert confirmer == agent.id
    end)
  end

  test "independent fact confirm and reject transactions produce exactly one decision" do
    request_id = Ecto.UUID.generate()

    {agent, id, revision_id} =
      db(fn ->
        agent = insert(:multica_agent)
        audit = %{actor_id: agent.id, channel: "mcp"}

        assert {:ok, %{"fact_id" => id, "pending_revision_id" => revision_id}} =
                 Facts.register(
                   %{request_id: request_id, subject: "Subject", statement: "A"},
                   audit
                 )

        {agent, id, revision_id}
      end)

    receipts = from r in Receipt, where: fragment("?->>'fact_id' = ?", r.payload, ^id)

    on_exit(fn -> cleanup_revision(agent, id, revision_id, request_id, receipts) end)

    caller = self()
    target = %{id: id, revision_id: revision_id}
    audit = %{actor_id: agent.id, channel: "http_api"}

    tasks =
      for command <- [
            fn -> Facts.confirm(Map.put(target, :expected_current_revision_id, nil), audit) end,
            fn -> Facts.reject(target, audit) end
          ] do
        Task.async(fn ->
          send(caller, {:ready, self()})

          receive do
            :start -> db(command)
          end
        end)
      end

    for _ <- tasks do
      assert_receive {:ready, _}, 2_000
    end

    for task <- tasks, do: send(task.pid, :start)

    assert [
             {:error, {:fact_revision_conflict, %{pending_revision_id: nil}}},
             {:ok, %{status: status, reviewed_at: time}}
           ] = Enum.sort(Task.await_many(tasks))

    assert status in ["confirmed", "rejected"]

    db(fn ->
      replay =
        case status do
          "confirmed" -> Facts.confirm(Map.put(target, :expected_current_revision_id, nil), audit)
          "rejected" -> Facts.reject(target, audit)
        end

      assert {:ok, %{reviewed_at: ^time}} = replay

      assert [^status] =
               Repo.all(
                 from r in receipts,
                   where: r.type == "fact.updated",
                   select: fragment("?->>'change'", r.payload)
               )

      assert %{pending_revision_id: nil, current_revision_id: current} = Repo.get!(Fact, id)
      assert current == if(status == "confirmed", do: revision_id, else: nil)
    end)
  end

  defp cleanup_revision(agent, id, revision_id, request_id, receipts) do
    db(fn ->
      jobs = Repo.all(from r in receipts, select: r.job_id)
      Repo.delete_all(receipts)

      Repo.delete_all(
        from j in Oban.Job,
          where: j.id in ^jobs or fragment("?->>'revision_id' = ?", j.args, ^revision_id)
      )

      Repo.delete_all(from c in "knowledge_changes", where: c.resource_id == ^Ecto.UUID.dump!(id))
      Repo.delete_all(from r in "knowledge_requests", where: r.request_id == ^request_id)

      Repo.update_all(from(f in Fact, where: f.id == ^id),
        set: [current_revision_id: nil, pending_revision_id: nil]
      )

      Repo.delete!(Repo.get!(FactRevision, revision_id))
      Repo.delete!(Repo.get!(Fact, id))
      Repo.delete!(agent)
    end)
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
