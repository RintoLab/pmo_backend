defmodule RintoPMO.EventBusConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.{EventBus, Repo}
  alias RintoPMO.EventBus.{Delivery, InboundWebhook, InboundWebhooks, Instance}

  alias RintoPMO.EventBus.{
    NotificationRule,
    ProcessEvent,
    Receipt,
    Routing,
    Rule,
    Target,
    Targets
  }

  test "separate database transactions racing on one key enqueue exactly once" do
    key = Ecto.UUID.generate()

    assert_one_receipt(%{
      "source" => "test-adapter",
      "type" => "conversation.stage_completed",
      "event_id" => key,
      "payload" => %{
        "agent_id" => "agent-1",
        "context" => %{"type" => "issue", "id" => "issue-1"}
      }
    })
  end

  test "concurrent agent notification replays enqueue once" do
    assert_one_receipt(%{
      "source" => "multica",
      "type" => "agent.notification",
      "event_id" => Ecto.UUID.generate(),
      "payload" => %{
        "card" => %{"schema" => "2.0", "body" => %{"elements" => [%{"tag" => "hr"}]}}
      }
    })
  end

  defp assert_one_receipt(envelope) do
    source = "external/" <> envelope["source"]
    key = envelope["event_id"]
    query = from r in Receipt, where: r.source == ^source and r.event_id == ^key

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        ids = Repo.all(from r in query, select: r.job_id)
        Repo.delete_all(from j in Oban.Job, where: j.id in ^ids)
        Repo.delete_all(query)
      end)
    end)

    replies =
      1..10
      |> Task.async_stream(
        fn _ -> Sandbox.unboxed_run(Repo, fn -> EventBus.submit_declared(envelope) end) end,
        max_concurrency: 10
      )
      |> Enum.map(fn {:ok, {:ok, ack}} -> ack end)

    assert [%{receipt_id: id}] = Enum.reject(replies, & &1.duplicate)
    assert Enum.count(replies, &(&1.receipt_id == id and &1.duplicate)) == 9

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.aggregate(query, :count) == 1

      assert Repo.aggregate(from(j in Oban.Job, where: j.args == ^%{"receipt_id" => id}), :count) ==
               1
    end)
  end

  test "inbound admission waiting on a deleted address returns not_found without enqueuing" do
    assert {:ok, %{id: id}} = db(fn -> InboundWebhooks.create(%{"name" => "Ingress race"}) end)

    on_exit(fn ->
      db(fn ->
        delete_receipts(from r in Receipt, where: r.inbound_webhook_id == ^id)
        Repo.delete_all(from w in InboundWebhook, where: w.id == ^id)
      end)
    end)

    event = %{
      "action" => "in_progress",
      "repository" => %{"full_name" => "test/repo"},
      "workflow" => %{"name" => "test"},
      "workflow_run" => %{"id" => 1}
    }

    assert {:ok, admission} =
             transaction(fn ->
               assert {:ok, :deleted} = InboundWebhooks.delete(id)

               during_transaction(fn ->
                 EventBus.submit_inbound(id, [{"x-gitea-event", "workflow_run"}], event)
               end)
             end)

    assert {:error, :not_found} = Task.await(admission)
    refute db(fn -> Repo.exists?(from r in Receipt, where: r.inbound_webhook_id == ^id) end)
  end

  test "target deletion counts rule selections committed while waiting for the logical target" do
    target = target_fixture()

    assert {:ok, deletion} =
             transaction(fn ->
               assert {:ok, _} = Routing.create(rule_attrs(target))
               during_transaction(fn -> Targets.delete(target) end)
             end)

    assert {:error, {:notification_in_use, %{blockers: %{rule_selections: 1}}}} =
             Task.await(deletion)

    db(fn ->
      assert Repo.get(Target, target)
      assert Repo.exists?(from r in Rule, where: r.target_id == ^target)
    end)
  end

  test "routing with a stale selection cannot reserve a delivery for a deleted rule" do
    target = target_fixture()

    assert {:ok, %{id: rule}} = db(fn -> Routing.create(rule_attrs(target)) end)

    assert {:ok, %{receipt_id: receipt}} =
             db(fn ->
               EventBus.submit_declared(%{
                 "source" => "multica",
                 "event_id" => Ecto.UUID.generate(),
                 "type" => "conversation.stage_completed",
                 "payload" => %{
                   "context" => %{"type" => "issue", "id" => "fixture"},
                   "agent_id" => "fixture"
                 }
               })
             end)

    # ExUnit runs on_exit callbacks in reverse order; clear evidence before the target.
    on_exit(fn -> db(fn -> delete_receipts(from r in Receipt, where: r.id == ^receipt) end) end)
    job = db(fn -> Repo.get!(Oban.Job, Repo.get!(Receipt, receipt).job_id) end)

    assert {:ok, routing} =
             transaction(fn ->
               assert {:ok, :deleted} = Routing.delete(rule)
               during_transaction(fn -> ProcessEvent.perform(job) end)
             end)

    assert :ok = Task.await(routing)

    assert {:ok, %{processing: %{state: "no_match"}, deliveries: []}} =
             db(fn -> EventBus.lookup(receipt) end)
  end

  defp rule_attrs(target) do
    %{
      "name" => "Race test",
      "enabled" => true,
      "events" => ["conversation.stage_completed"],
      "target_ids" => [target]
    }
  end

  defp target_fixture do
    assert {:ok, %{id: target}} =
             db(fn ->
               Targets.register(%{
                 "channel" => "webhook",
                 "name" => "Race target",
                 "destination_url" => "http://localhost/probe"
               })
             end)

    on_exit(fn ->
      db(fn ->
        rule_ids = Repo.all(from r in Rule, where: r.target_id == ^target, select: r.rule_id)
        Repo.delete_all(from r in Rule, where: r.target_id == ^target)
        Repo.delete_all(from r in NotificationRule, where: r.id in ^rule_ids)
        Repo.delete_all(from t in Target, where: t.id == ^target)
      end)
    end)

    target
  end

  defp delete_receipts(query) do
    ids = Repo.all(from r in query, select: r.id)
    instances = from i in Instance, where: i.receipt_id in ^ids

    deliveries =
      from d in Delivery, where: d.instance_id in subquery(from i in instances, select: i.id)

    jobs =
      Repo.all(from r in query, select: r.job_id) ++
        Repo.all(from d in deliveries, select: d.job_id)

    Repo.delete_all(from j in Oban.Job, where: j.id in ^jobs)
    Repo.delete_all(deliveries)
    Repo.delete_all(instances)
    Repo.delete_all(query)
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
  defp transaction(fun), do: db(fn -> Repo.transact(fn -> {:ok, fun.()} end) end)

  # Verify the losing operation really overlaps a database lock; a shared
  # sandbox connection or two unsynchronized Task calls wouldn't prove this.
  defp during_transaction(fun) do
    parent = self()

    task =
      Task.async(fn ->
        db(fn ->
          %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:db_backend, pid})
          fun.()
        end)
      end)

    assert_receive {:db_backend, pid}, 2_000
    assert await_blocked(pid, System.monotonic_time(:millisecond) + 2_000)
    task
  end

  defp await_blocked(pid, deadline) do
    case Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]) do
      %{rows: [[true]]} -> true
      _ -> System.monotonic_time(:millisecond) < deadline and await_blocked(pid, deadline)
    end
  end
end
