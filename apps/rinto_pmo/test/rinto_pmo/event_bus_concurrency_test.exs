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

  test "the contender can take over when the insert winner rolls back" do
    id = address()
    event = agent()

    assert {:error, contender} =
             db(fn ->
               Repo.transact(fn ->
                 Repo.insert!(%Receipt{
                   source: "external/multica",
                   type: event["type"],
                   event_id: event["event_id"],
                   inbound_webhook_id: id,
                   payload: event["payload"],
                   accepted_at: DateTime.utc_now(),
                   digest: <<1>>
                 })

                 {:error, during_transaction(fn -> EventBus.submit_inbound(id, [], event) end)}
               end)
             end)

    assert {:ok, %{duplicate: false, receipt_id: receipt}} = Task.await(contender)

    assert {:ok, %{duplicate: true, receipt_id: ^receipt}} =
             db(fn -> EventBus.submit_inbound(id, [], event) end)

    assert {:error, {:notification_in_use, %{blockers: %{receipts: 1}}}} =
             db(fn -> InboundWebhooks.delete(id) end)
  end

  test "enable cannot use stale selections while a replacement is committing" do
    target = target_fixture()
    attrs = rule_attrs(target)
    {:ok, %{id: id}} = db(fn -> Routing.create(attrs) end)

    assert {:ok, enable} =
             transaction(fn ->
               assert {:ok, _} =
                        Routing.update(id, %{
                          attrs
                          | "events" => ["document.published"],
                            "enabled" => false
                        })

               during_transaction(fn -> Routing.toggle(id, %{"enabled" => true}) end)
             end)

    assert {:error, :invalid_fields} = Task.await(enable)
    refute db(fn -> Repo.get!(NotificationRule, id).enabled end)
  end

  defp address do
    {:ok, %{id: id}} = db(fn -> InboundWebhooks.create(%{"name" => "Concurrent"}) end)

    on_exit(fn ->
      db(fn ->
        delete_receipts(from r in Receipt, where: r.inbound_webhook_id == ^id)
        Repo.delete_all(from w in InboundWebhook, where: w.id == ^id)
      end)
    end)

    id
  end

  defp agent do
    %{
      "source" => "multica",
      "type" => "agent.notification",
      "event_id" => Ecto.UUID.generate(),
      "payload" => %{
        "card" => %{"schema" => "2.0", "body" => %{"elements" => [%{"tag" => "hr"}]}}
      }
    }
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
    address = address()
    target = target_fixture()

    attrs =
      rule_attrs(target)
      |> Map.delete("events")
      |> Map.put("inputs", [%{"source_id" => address, "type" => "agent.notification"}])

    assert {:ok, %{id: rule}} = db(fn -> Routing.create(attrs) end)

    assert {:ok, %{receipt_id: receipt}} =
             db(fn -> EventBus.submit_inbound(address, [], agent()) end)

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
      "events" => ["document.created"],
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
