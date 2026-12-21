defmodule RintoPMO.PersistentQueueTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.{EventBus, Repo}
  alias RintoPMO.EventBus.{Attempt, ChannelMessage, Deliver, Delivery, History, Instance}
  alias RintoPMO.EventBus.{PersistentQueue, Receipt, Routing, Target, Targets}

  setup do
    supervisor = start_supervised!(Task.Supervisor)
    prefix = Ecto.UUID.generate()

    on_exit(fn ->
      db(fn ->
        receipts = from r in Receipt, where: like(r.event_id, ^(prefix <> "%"))

        instances =
          from i in Instance, where: i.receipt_id in subquery(from(r in receipts, select: r.id))

        deliveries =
          from d in Delivery, where: d.instance_id in subquery(from(i in instances, select: i.id))

        ids = from d in deliveries, select: d.id

        jobs =
          from j in Oban.Job,
            where:
              fragment("?->>'delivery_id'", j.args) in subquery(
                from(d in deliveries, select: fragment("?::text", d.id))
              )

        Repo.delete_all(from m in ChannelMessage, where: m.delivery_id in subquery(ids))
        Repo.delete_all(from a in Attempt, where: a.delivery_id in subquery(ids))
        Repo.delete_all(jobs)
        Repo.delete_all(deliveries)
        Repo.delete_all(instances)
        Repo.delete_all(receipts)
        targets = from t in Target, where: like(t.name, ^(prefix <> "%"))

        Repo.delete_all(
          from s in EventBus.Rule,
            where: s.target_id in subquery(from(t in targets, select: t.id))
        )

        Repo.delete_all(from r in EventBus.NotificationRule, where: r.name == ^prefix)
        Repo.delete_all(targets)
      end)
    end)

    %{supervisor: supervisor, prefix: prefix}
  end

  test "concurrent normalized creations have exactly one winner", %{prefix: prefix} = context do
    name = prefix <> "-race"

    {id, contender} =
      tx(fn ->
        id = target(name)

        contender =
          on_lock(context, fn ->
            Targets.register(%{"channel" => "persistent", "name" => " #{name} "})
          end)

        {id, contender}
      end)

    assert {:error, :channel_name_taken} = Task.await(contender)
    assert [%{id: ^id}] = db(fn -> Enum.filter(Targets.list(), &(&1.name == name)) end)
  end

  test "two physical connections race one unread by name and ID; channel B is independent",
       %{prefix: prefix} = context do
    {a, b, name, ajob, bjob} =
      db(fn ->
        name = prefix <> "-a"
        a = target(name)
        b = target(prefix <> "-b")
        receipt = receipt(prefix)
        {a, b, name, job(a, receipt), job(b, receipt)}
      end)

    db(fn ->
      assert :ok = Deliver.perform(ajob)
      assert :ok = Deliver.perform(bjob)
    end)

    contender =
      tx(fn ->
        assert [%{seq: "1", delivery_id: id}] =
                 messages(%{"mode" => "unread", "channel_name" => name})

        assert id == ajob.args["delivery_id"]
        contender = on_lock(context, fn -> messages(unread(a)) end)

        parallel =
          Task.Supervisor.async_nolink(context.supervisor, fn ->
            db(fn -> messages(unread(b)) end)
          end)

        assert [%{delivery_id: other}] = Task.await(parallel)
        assert other == bjob.args["delivery_id"]
        contender
      end)

    assert [] = Task.await(contender)
    assert [%{seq: "1"}] = db(fn -> messages(read(a)) end)
  end

  test "rollback does not take unread or introduce a hole before the next consumer",
       %{prefix: prefix} = context do
    a =
      db(fn ->
        a = target(prefix <> "-rollback")
        for _ <- 1..3, do: assert(:ok == Deliver.perform(job(a, receipt(prefix))))
        a
      end)

    small = Map.put(unread(a), "limit", 1)

    assert {:error, contender} =
             db(fn ->
               Repo.transact(fn ->
                 assert [%{seq: "1"}] = messages(small)
                 {:error, on_lock(context, fn -> messages(small) end)}
               end)
             end)

    assert [%{seq: "1"}] = Task.await(contender)
    assert [%{seq: "2"}, %{seq: "3"}] = db(fn -> messages(unread(a)) end)
    assert [%{seq: "2"}, %{seq: "3"}] = db(fn -> messages(Map.put(read(a), "after_seq", "1")) end)
  end

  test "ingress-first and pull-first use the new snapshot after waiting, including at capacity",
       %{prefix: prefix} = context do
    {a, next} =
      db(fn ->
        a = target(prefix <> "-full")
        bulk_window(a, prefix, 1_000, 0)
        {a, job(a, receipt(prefix))}
      end)

    one = Map.put(unread(a), "limit", 1)

    pull =
      tx(fn ->
        assert :ok = Deliver.perform(next)
        on_lock(context, fn -> messages(one) end)
      end)

    assert [%{seq: "2"}] = Task.await(pull)

    {next, old} = db(fn -> {job(a, receipt(prefix)), Repo.aggregate(rows(a), :max, :seq)} end)

    sender =
      tx(fn ->
        assert [%{seq: "3"}] = messages(one)
        on_lock(context, fn -> Deliver.perform(next) end)
      end)

    assert :ok = Task.await(sender)
    assert db(fn -> Repo.aggregate(rows(a), :max, :seq) end) == old + 1
    assert [%{seq: "3"}] = db(fn -> messages(Map.put(read(a), "after_seq", "2")) end)
    assert [%{seq: "4"}] = db(fn -> messages(one) end)
  end

  test "1000 rows per channel, both kinds of rows count and old jobs cannot revive them", %{
    prefix: prefix
  } do
    db(fn ->
      a = target(prefix <> "-a")
      b = target(prefix <> "-b")
      c = target(prefix <> "-c")

      old_a = job(a, receipt(prefix))
      old_b = job(b, receipt(prefix))
      assert :ok = Deliver.perform(old_a)
      assert :ok = Deliver.perform(old_b)
      assert [%{seq: "1"}] = messages(unread(a))
      bulk_window(a, prefix, 999, 1, 1)
      bulk_window(b, prefix, 999, 0, 1)
      bulk_window(c, prefix, 1_000, 1_000)

      for target <- [a, a, b], do: assert(:ok == Deliver.perform(job(target, receipt(prefix))))

      for {id, first, last} <- [{a, 3, 1_002}, {b, 2, 1_001}, {c, 1, 1_000}] do
        assert Enum.to_list(first..last) ==
                 Repo.all(from m in rows(id), order_by: m.seq, select: m.seq)
      end

      assert [] = messages(read(a))
      assert [] = messages(read(b))
      assert [%{seq: "1"} | _] = messages(read(c))
      assert [%{seq: "3"} | _] = messages(unread(a))
      assert [%{seq: "2"} | _] = messages(unread(b))
      assert [%{seq: "3"} | _] = messages(Map.put(read(a), "after_seq", "2"))

      for old <- [old_a, old_b] do
        id = old.args["delivery_id"]
        assert :ok = Deliver.perform(old)
        assert :ok = Deliver.perform(%{old | attempt: 2})
        refute Repo.exists?(from m in ChannelMessage, where: m.delivery_id == ^id)
        assert %Delivery{outcome: "succeeded", attempts: 1} = Repo.get!(Delivery, id)
        assert %Attempt{state: "succeeded"} = Repo.get_by!(Attempt, delivery_id: id, number: 1)
      end

      assert {:error, {:notification_in_use, %{blockers: %{deliveries: 1_002}}}} =
               Targets.delete(a)
    end)
  end

  test "real rollback after trimming, retry budget and manual retry leave one original delivery",
       %{prefix: prefix} do
    {a, rule, original} =
      db(fn ->
        a = target(prefix <> "-fault")
        bulk_window(a, prefix, 1_000, 0)

        assert {:ok, %{id: rule}} =
                 Routing.create(%{
                   "name" => prefix,
                   "enabled" => true,
                   "events" => ["document.created"],
                   "target_ids" => [a]
                 })

        {a, rule, job(a, receipt(prefix), rule)}
      end)

    id = original.args["delivery_id"]

    with_attempt_failure(id, fn ->
      db(fn ->
        for attempt <- [1, 5] do
          assert {:error, :queue_unavailable} = Deliver.perform(%{original | attempt: attempt})
          assert window_bounds(a) == {1, 1_000}
          refute Repo.exists?(from m in ChannelMessage, where: m.delivery_id == ^id)
        end

        assert %Attempt{state: "retry"} = Repo.get_by!(Attempt, delivery_id: id, number: 1)
        assert %Attempt{state: "failed"} = Repo.get_by!(Attempt, delivery_id: id, number: 5)
        assert %Delivery{outcome: "failed", uncertain: false} = Repo.get!(Delivery, id)
      end)
    end)

    db(fn ->
      assert {:ok, %{delivery_id: ^id, state: "pending"}} = History.retry(rule, id)
      assert {:error, :not_retryable} = History.retry(rule, id)
      assert :ok = Deliver.perform(original)
      send_job = Repo.get!(Oban.Job, Repo.get!(Delivery, id).job_id)
      assert send_job.max_attempts == 1
      assert :ok = Deliver.perform(%{send_job | attempt: 1})
      assert :ok = Deliver.perform(%{send_job | attempt: 1})
      assert %ChannelMessage{seq: 1_001} = Repo.get_by!(ChannelMessage, delivery_id: id)
      assert window_bounds(a) == {2, 1_001}

      assert %Delivery{outcome: "succeeded", attempts: 6, uncertain: false} =
               Repo.get!(Delivery, id)

      assert %Attempt{state: "succeeded"} = Repo.get_by!(Attempt, delivery_id: id, number: 6)
      assert {:error, :not_retryable} = History.retry(rule, id)
    end)
  end

  defp with_attempt_failure(id, run) do
    db(fn ->
      Repo.query!("""
      CREATE FUNCTION pmo_test_queue_attempt_rollback() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.delivery_id = '#{id}' AND NEW.state = 'succeeded' THEN
          RAISE EXCEPTION 'synthetic store failure' USING ERRCODE = '55P03';
        END IF;
        RETURN NEW;
      END; $$
      """)

      Repo.query!(
        "CREATE TRIGGER pmo_test_queue_attempt BEFORE INSERT ON bus_attempts FOR EACH ROW EXECUTE FUNCTION pmo_test_queue_attempt_rollback()"
      )
    end)

    try do
      run.()
    after
      db(fn ->
        Repo.query!("DROP TRIGGER pmo_test_queue_attempt ON bus_attempts")
        Repo.query!("DROP FUNCTION pmo_test_queue_attempt_rollback()")
      end)
    end
  end

  defp on_lock(%{supervisor: supervisor}, operation) do
    caller = self()
    ref = make_ref()

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        db(fn ->
          %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(caller, {ref, pid})
          operation.()
        end)
      end)

    assert_receive {^ref, pid}, 2_000
    assert blocked_by_this_backend?(pid, System.monotonic_time(:millisecond) + 3_000)
    task
  end

  defp blocked_by_this_backend?(pid, deadline) do
    case Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]) do
      %{rows: [[true]]} ->
        true

      _ ->
        System.monotonic_time(:millisecond) < deadline and blocked_by_this_backend?(pid, deadline)
    end
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp tx(fun) do
    assert {:ok, result} = db(fn -> Repo.transact(fn -> {:ok, fun.()} end) end)
    result
  end

  defp unread(id), do: %{"mode" => "unread", "channel_id" => id}
  defp read(id), do: %{unread(id) | "mode" => "read"}

  defp messages(params) do
    assert {:ok, %{messages: messages}} = PersistentQueue.pull(params)
    messages
  end

  defp target(name) do
    assert {:ok, %{id: id}} = Targets.register(%{"channel" => "persistent", "name" => name})
    id
  end

  defp receipt(prefix) do
    Repo.insert!(%Receipt{
      source: "pmo",
      type: "document.created",
      event_id: prefix <> Ecto.UUID.generate(),
      payload: %{"value" => "synthetic"},
      digest: <<1>>,
      accepted_at: DateTime.utc_now()
    })
  end

  defp instance(receipt),
    do:
      Repo.insert!(%Instance{
        receipt_id: receipt.id,
        triggered_at: DateTime.utc_now(),
        result: "matched"
      })

  defp job(target, receipt, rule \\ nil) do
    instance = Repo.get_by(Instance, receipt_id: receipt.id) || instance(receipt)

    delivery =
      Repo.insert!(%Delivery{
        target_id: target,
        instance_id: instance.id,
        channel: "persistent",
        rule_id: rule
      })

    {:ok, job} = Oban.insert(Deliver.new(%{delivery_id: delivery.id}))
    Repo.update!(Ecto.Changeset.change(delivery, job_id: job.id))
    %{Repo.get!(Oban.Job, job.id) | attempt: 1}
  end

  defp rows(id), do: from(m in ChannelMessage, where: m.channel_id == ^id)
  defp window_bounds(id), do: Repo.one!(from m in rows(id), select: {min(m.seq), max(m.seq)})

  defp bulk_window(channel_id, prefix, count, consumed, offset \\ 0) do
    now = DateTime.utc_now()

    ids =
      for seq <- 1..count,
          do: {seq, Ecto.UUID.generate(), Ecto.UUID.generate(), Ecto.UUID.generate()}

    Repo.insert_all(
      Receipt,
      Enum.map(ids, fn {_seq, id, _, _} ->
        %{
          id: id,
          source: "pmo",
          type: "document.created",
          event_id: prefix <> id,
          payload: %{},
          digest: <<1>>,
          accepted_at: now
        }
      end)
    )

    Repo.insert_all(
      Instance,
      Enum.map(ids, fn {_, receipt_id, id, _} ->
        %{id: id, receipt_id: receipt_id, result: "matched", triggered_at: now}
      end)
    )

    Repo.insert_all(
      Delivery,
      Enum.map(ids, fn {_, _, instance_id, id} ->
        %{
          id: id,
          target_id: channel_id,
          instance_id: instance_id,
          channel: "persistent",
          outcome: "succeeded",
          attempts: 1
        }
      end)
    )

    Repo.insert_all(
      ChannelMessage,
      Enum.map(ids, fn {seq, _, _, delivery_id} ->
        %{
          channel_id: channel_id,
          delivery_id: delivery_id,
          seq: seq + offset,
          read_at: if(seq <= consumed, do: now)
        }
      end)
    )
  end
end
