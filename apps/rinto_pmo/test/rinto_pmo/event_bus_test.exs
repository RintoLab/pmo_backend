defmodule RintoPMO.EventBusTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.EventBus
  alias RintoPMO.EventBus.{Deliver, Delivery, Instance, ProcessEvent, Receipt, Rule, Target}

  @behaviour RintoPMO.EventBus.Channel

  setup do
    previous = Application.get_env(:rinto_pmo, EventBus, [])

    allowed =
      for source <- ["ci", "build"],
          type <-
            ~w(finished started document.created agent.notification conversation.stage_completed gitea.workflow_run.started gitea.workflow_run.completed),
          into: %{},
          do: {{source, type}, __MODULE__}

    Application.put_env(:rinto_pmo, EventBus,
      external_events: allowed,
      channels: %{"counter" => __MODULE__}
    )

    on_exit(fn -> Application.put_env(:rinto_pmo, EventBus, previous) end)
  end

  def valid_payload?(payload), do: is_list(payload["steps"])

  @impl true
  def send_event(target_id, delivery_id, envelope) do
    send(self(), {:send_event, target_id, delivery_id, envelope.type})

    case Process.get({:result, target_id}, :ok) do
      :crash -> raise "interrupted"
      result -> result
    end
  end

  defp envelope do
    %{
      "source" => "untrusted",
      "type" => "finished",
      "event_id" => "123",
      "payload" => %{"steps" => ["one", "two"], "count" => 2}
    }
  end

  test "verified external and internal events are admitted before any routing" do
    event = envelope()
    assert {:error, :unknown_event} = EventBus.submit_verified("unknown", event)

    assert {:error, :unknown_event} =
             EventBus.submit_verified("ci", %{event | "type" => "unknown"})

    assert {:error, :invalid_payload} =
             EventBus.submit_verified("ci", %{event | "payload" => %{}})

    assert Repo.aggregate(Oban.Job, :count) == 0
    assert {:ok, %{receipt_id: id, duplicate: false}} = EventBus.submit_verified("ci", event)

    assert {:ok, %{receipt_id: ^id, processing: %{state: "pending"}, deliveries: []}} =
             EventBus.lookup({"external/ci", "123"})

    event_id = Ecto.UUID.generate()

    assert {:ok, :ok} =
             Repo.transact(fn ->
               result = EventBus.record_requirement_status(event_id, %{"sequence" => 2})
               {:ok, result}
             end)

    internal_id = Repo.get_by!(Receipt, source: "pmo", event_id: event_id).id
    assert Repo.aggregate(Receipt, :count) == 2
    assert Repo.aggregate(Instance, :count) == 0
    assert Repo.aggregate(Delivery, :count) == 0

    assert Enum.sort(Enum.map(Repo.all(Oban.Job), & &1.args)) ==
             Enum.sort([%{"receipt_id" => id}, %{"receipt_id" => internal_id}])
  end

  test "trusted adapters and PMO route the same type only to their own targets" do
    type = "document.created"
    ci = target()
    internal = target()
    Repo.insert!(%Rule{source: "external/ci", type: type, target_id: ci.id})
    Repo.insert!(%Rule{source: "pmo", type: type, target_id: internal.id})

    assert {:ok, %{receipt_id: external}} =
             EventBus.submit_verified("ci", %{envelope() | "type" => type})

    {:ok, :ok} =
      Repo.transact(fn ->
        {:ok, EventBus.record_document(type, %{"document_id" => Ecto.UUID.generate()})}
      end)

    pmo = Repo.get_by!(Receipt, source: "pmo").id

    for {id, target} <- [{external, ci}, {pmo, internal}] do
      assert :ok = ProcessEvent.perform(Repo.get!(Oban.Job, Repo.get!(Receipt, id).job_id))
      target_id = target.id

      assert %{
               processing: %{state: "matched"},
               deliveries: [%{target_id: ^target_id, delivery_id: delivery}]
             } = report(id)

      assert :ok = Deliver.perform(delivery_job(target))
      assert_received {:send_event, ^target_id, ^delivery, ^type}
    end

    refute_received {:send_event, _, _, _}
  end

  test "configured validators cannot claim reserved notification protocols" do
    for type <-
          ~w(agent.notification conversation.stage_completed gitea.workflow_run.started gitea.workflow_run.completed) do
      assert {:error, :unknown_event} =
               EventBus.submit_verified("ci", %{envelope() | "type" => type})
    end

    refute Repo.exists?(Receipt)
  end

  test "cannot acknowledge a nested admission that the business transaction could still roll back" do
    event = envelope()

    assert {:error, :admission_unavailable} =
             Repo.transact(fn -> EventBus.submit_verified("ci", event) end)

    refute Repo.exists?(Receipt)
    refute Repo.exists?(Oban.Job)
    assert {:ok, %{duplicate: false}} = EventBus.submit_verified("ci", event)
    assert Repo.aggregate(Oban.Job, :count) == 1
  end

  test "original key survives lost acknowledgment, payload order matters only for arrays" do
    event = envelope()
    assert {:ok, %{receipt_id: id}} = EventBus.submit_verified("ci", event)
    reordered = put_in(event["payload"], Map.new(Enum.reverse(Map.to_list(event["payload"]))))
    assert {:ok, %{receipt_id: ^id, duplicate: true}} = EventBus.submit_verified("ci", reordered)

    assert {:error, :idempotency_conflict} =
             EventBus.submit_verified("ci", %{event | "type" => "started"})

    assert {:error, :idempotency_conflict} =
             EventBus.submit_verified("ci", put_in(event["payload"]["steps"], ["two", "one"]))

    assert {:ok, %{receipt_id: different}} = EventBus.submit_verified("build", event)
    refute id == different
    assert Repo.aggregate(Oban.Job, :count) == 2
    assert Repo.get!(Receipt, id).payload == event["payload"]
  end

  test "rules are read at processing, deduplicated by target, then frozen" do
    a = target()
    b = target()
    rule = rule(a)
    {id, job} = accept()
    persist(rule, target_id: b.id)
    rule(b)
    assert :ok = ProcessEvent.perform(job)
    persist(rule, target_id: a.id)
    assert :ok = ProcessEvent.perform(job)

    assert %{
             processing: %{state: "matched"},
             deliveries: [%{target_id: target_id}],
             approval_sync: nil
           } = report(id)

    assert target_id == b.id
    assert Repo.aggregate(Oban.Job, :count) == 2
  end

  test "no_match never broadcasts or backfills" do
    rule = rule(target())
    persist(rule, enabled: false)
    {id, job} = accept()
    assert :ok = ProcessEvent.perform(job)
    persist(rule, enabled: true)
    assert :ok = ProcessEvent.perform(job)
    assert %{processing: %{state: "no_match"}, deliveries: [], approval_sync: nil} = report(id)
    assert Repo.aggregate(Oban.Job, :count) == 1
  end

  test "exhausted processing is not no_match and a replay cannot start a new budget" do
    rule(target())
    {id, job} = accept()
    # An ordinary enqueue refusal, not a simulated database outage.
    assert {:error, :enqueue_failed} =
             ProcessEvent.process(%{job | attempt: job.max_attempts}, fn _ ->
               {:error, :unavailable}
             end)

    Repo.delete!(job)

    assert %{processing: %{state: "failed", reason: "enqueue_failed"}, deliveries: []} =
             report(id)

    assert {:ok, %{receipt_id: ^id, duplicate: true}} = EventBus.submit_verified("ci", envelope())
    assert Repo.aggregate(Oban.Job, :count) == 0
  end

  test "stopped and pruned jobs are not mistaken for completed processing" do
    {id, job} = accept()
    persist(job, state: "discarded")
    assert report(id).processing.state == "stopped"
    Repo.delete!(job)
    assert report(id).processing.state == "unconfirmed_no_active_job"
  end

  for final <- [:ok, :temporary] do
    @final final
    test "B retries independently of successful A: #{@final}" do
      a = target()
      b = target()
      rule(a)
      rule(b)
      {id, process} = accept()
      assert :ok = ProcessEvent.perform(process)
      job_a = delivery_job(a)
      job_b = delivery_job(b)
      id_a = job_a.args["delivery_id"]
      id_b = job_b.args["delivery_id"]
      assert :ok = Deliver.perform(job_a)
      assert_received {:send_event, _, ^id_a, "finished"}
      Process.put({:result, b.id}, {:error, :temporary})
      assert {:error, :temporary} = Deliver.perform(job_b)
      assert_received {:send_event, _, ^id_b, "finished"}
      at = DateTime.utc_now()
      persist(job_b, state: "retryable", scheduled_at: at)

      assert %{state: "retrying", next_attempt_at: ^at, reason: "temporary", uncertain: false} =
               result(id, b)

      Process.put({:result, b.id}, if(@final == :ok, do: :ok, else: {:error, :temporary}))
      reply = Deliver.perform(%{job_b | attempt: 2, max_attempts: 2})
      assert reply == if(@final == :ok, do: :ok, else: {:error, :temporary})
      assert_received {:send_event, _, ^id_b, "finished"}
      Repo.delete!(job_b)
      assert :ok = Deliver.perform(%{job_a | attempt: 2})
      assert %{attempts: 1, state: "succeeded"} = result(id, a)
      assert %{attempts: 2, state: state, delivery_id: ^id_b} = result(id, b)
      assert state == if(@final == :ok, do: "succeeded", else: "failed")
      refute_received {:send_event, _, _, _}
    end
  end

  test "a crash after send leaves uncertainty; revoked targets are not called on retry" do
    b = target()
    rule(b)
    {id, process} = accept()
    assert :ok = ProcessEvent.perform(process)
    job = delivery_job(b)
    Process.put({:result, b.id}, :crash)
    assert_raise RuntimeError, fn -> Deliver.perform(job) end
    assert_received {:send_event, _, _, _}
    persist(b, enabled: false)
    assert :ok = Deliver.perform(%{job | attempt: 2})
    assert %{state: "unconfirmed", uncertain: true, reason: "target_revoked"} = result(id, b)
    refute_received {:send_event, _, _, _}
  end

  defp accept do
    {:ok, %{receipt_id: id}} = EventBus.submit_verified("ci", envelope())
    job = Repo.get!(Oban.Job, Repo.get!(Receipt, id).job_id)
    {id, %{job | attempt: 1}}
  end

  defp target, do: Repo.insert!(%Target{channel: "counter"})

  defp rule(target),
    do: Repo.insert!(%Rule{source: "external/ci", type: "finished", target_id: target.id})

  defp persist(record, fields), do: Repo.update!(Ecto.Changeset.change(record, fields))

  defp report(id) do
    {:ok, result} = EventBus.lookup(id)
    result
  end

  defp result(id, target), do: Enum.find(report(id).deliveries, &(&1.target_id == target.id))

  defp delivery_job(target) do
    delivery = Repo.get_by!(Delivery, target_id: target.id)
    job = Repo.get!(Oban.Job, delivery.job_id)
    assert job.args == %{"delivery_id" => delivery.id}
    %{job | attempt: 1}
  end
end
