defmodule RintoPMO.Knowledge.ApprovalConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Change, Fact, FactExploration, FactRevision, Facts, Habits}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Repo

  test "two independent DB transactions approve the same generation only once" do
    request_id = UUIDv7.generate()

    {agent, id, revision_id} =
      db(fn ->
        agent = insert(:multica_agent)

        assert {:ok, %{"habit_id" => id, "pending_revision_id" => revision_id}} =
                 LegacyKnowledgeFixture.register(
                   Habits,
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
      assert [%{type: "habit.revision_decided", payload: %{"change" => "confirmed"}, job_id: job}] =
               Repo.all(from r in receipts, where: r.type == "habit.revision_decided")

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
                 LegacyKnowledgeFixture.register(
                   Facts,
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
                   where: r.type == "fact.revision_decided",
                   select: fragment("?->>'change'", r.payload)
               )

      assert %{pending_revision_id: nil, current_revision_id: current} = Repo.get!(Fact, id)
      assert current == if(status == "confirmed", do: revision_id, else: nil)
    end)
  end

  test "Habit enqueue failure rolls back the request and lets the same question retry" do
    request_id = Ecto.UUID.generate()

    {agent, id, revision} =
      db(fn ->
        agent = insert(:multica_agent)
        audit = %{actor_id: agent.id, channel: "mcp"}

        assert {:ok, %{"habit_id" => id, "pending_revision_id" => revision}} =
                 LegacyKnowledgeFixture.register(
                   Habits,
                   %{statement: "Rules for handoff", request_id: request_id},
                   audit
                 )

        {agent, id, revision}
      end)

    receipts = from(r in Receipt, where: fragment("?->>'resource_id' = ?", r.payload, ^id))
    on_exit(fn -> cleanup_revision(agent, id, revision, request_id, receipts) end)
    request = %{id: id, revision_id: revision, question: "Which teams?", request_id: request_id}
    audit = %{actor_id: agent.id, channel: "manual_test"}
    exploration_receipts = from r in receipts, where: r.type == "habit.exploration_requested"

    db(fn ->
      # Use independent transactions so PostgreSQL can abort the insert without
      # also rolling back the sandbox's encompassing test transaction.
      Repo.query!("""
      CREATE FUNCTION test_reject_exploration_enqueue() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF EXISTS (SELECT 1 FROM bus_receipts WHERE id = (NEW.args->>'receipt_id')::uuid
             AND type = 'habit.exploration_requested' AND payload->>'resource_id' = TG_ARGV[0])
        THEN
          RAISE EXCEPTION 'test: routing queue unavailable';
        END IF;
        RETURN NEW;
      END
      $$
      """)

      try do
        Repo.query!("""
        CREATE TRIGGER test_reject_exploration_enqueue BEFORE INSERT ON oban_jobs
        FOR EACH ROW WHEN (NEW.worker = 'RintoPMO.EventBus.ProcessEvent')
        EXECUTE FUNCTION test_reject_exploration_enqueue('#{id}')
        """)

        assert {:error, :admission_unavailable} = Habits.request_exploration(request, audit)
        assert [%{action: "created"}] = Change.list(:habit, id)
        refute Repo.exists?(exploration_receipts)

        refute Repo.exists?(
                 from r in "knowledge_requests",
                   where:
                     r.operation == "habit_exploration_request" and
                       r.request_id == ^request_id
               )
      after
        Repo.query!("DROP FUNCTION test_reject_exploration_enqueue() CASCADE")
      end
    end)

    results =
      1..2
      |> Task.async_stream(fn _ -> db(fn -> Habits.request_exploration(request, audit) end) end)
      |> Enum.to_list()

    assert [
             {:ok, {:ok, %{"exploration_request_id" => request_id_result}}},
             {:ok, {:ok, %{"exploration_request_id" => request_id_result}}}
           ] = results

    db(fn ->
      assert [%{action: "exploration_requested"}, %{action: "created"}] = Change.list(:habit, id)

      assert %Receipt{job_id: job, payload: %{"exploration_request_id" => ^request_id_result}} =
               Repo.one!(exploration_receipts)

      assert Repo.get!(Oban.Job, job)
      refute Repo.exists?(FactExploration)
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

      fact = Repo.get!(Fact, id)
      fact_rev = Repo.get!(FactRevision, revision_id)

      if fact_rev.document_revision_id do
        Repo.delete_all(
          from j in Oban.Job,
            where:
              j.worker == "RintoPMO.Documents.ChunkIndexWorker" and
                fragment("?->>'revision_id' = ?", j.args, ^fact_rev.document_revision_id)
        )
      end

      Repo.delete!(fact_rev)
      Repo.delete!(fact)

      if fact.document_id do
        Repo.delete_all(from d in RintoPMO.Documents.Document, where: d.id == ^fact.document_id)
      end

      Repo.delete!(agent)
    end)
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
