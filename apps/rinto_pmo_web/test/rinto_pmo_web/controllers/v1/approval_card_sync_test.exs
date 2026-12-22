defmodule RintoPMOWeb.V1.ApprovalCardSyncTest do
  use RintoPMOWeb.ConnCase, async: false
  import Ecto.Query
  import ExUnit.CaptureLog

  alias RintoPMO.{EventBus, Notify, Repo}

  alias RintoPMO.EventBus.{
    ApprovalCard,
    ApprovalDecision,
    Attempt,
    Deliver,
    Delivery,
    KnowledgeApproval,
    KnowledgeCard,
    ProcessEvent,
    Receipt,
    Routing,
    SyncApprovalCard,
    Target,
    Targets
  }

  alias RintoPMO.Knowledge.{Change, Facts, Habits, Labels}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Notify.Bot

  setup do
    old = Application.get_env(:rinto_pmo, Notify, [])
    Application.put_env(:rinto_pmo, Notify, req_options: [plug: {Req.Test, __MODULE__}])
    on_exit(fn -> Application.put_env(:rinto_pmo, Notify, old) end)
    Req.Test.set_req_test_to_shared()
    stub(&respond/3)
    :ok
  end

  for {change, type, context} <- [{:disable, "fact", Facts}, {:rebind, "habit", Habits}] do
    @target_change change
    @type_under_review type
    @knowledge_context context
    test "#{change}: only still-active original bindings are patched; webhook keeps its result",
         %{conn: conn} do
      t1 = target("T1")
      t2 = target("T2")
      t3 = target("T3")
      type = @type_under_review
      context = @knowledge_context
      route([t1.id, t2.id], ["#{type}.revision_proposed"])
      hook = webhook()
      route([t3.id, hook], ["#{type}.revision_decided"])

      item = register(context)
      drain()
      assert_receive {:post, "T1", d1, _}
      assert_receive {:post, "T2", d2, _}
      original = message(d1)
      assert d1 != d2
      invalidate(t2, @target_change)

      reject(context, conn, item)
      result = receipt("#{type}.revision_decided")
      drain()
      assert_receive {:patch, ^original, body}
      assert Jason.encode!(body) =~ "已拒绝"
      assert_receive {:webhook, envelope}

      assert envelope == %{
               "type" => result.type,
               "source" => "pmo",
               "event_id" => result.event_id,
               "payload" => result.payload
             }

      assert_result("T3", item, "已拒绝")
      refute_received {:patch, _, _}
      refute_received {:post, _, _, _}

      assert %{state: "failed", reason: "target_revoked"} =
               Repo.get_by!(ApprovalCard, delivery_id: d2)

      assert_mixed_report(result, item, hook, t3.id, [{t1, d1}, {t2, d2}])

      replay_rejection(context, conn, item)
      assert %{success: 0} = drain()
      assert_next_pending(context, item, t1, [d1, d2], type)
    end
  end

  for {type, context} <- [{:fact, Facts}, {:habit, Habits}] do
    @type_under_review type
    @knowledge_context context
    test "#{type}: proposal, result, both, and neither are independent subscriptions", %{
      conn: conn
    } do
      type = @type_under_review
      context = @knowledge_context
      proposed = "#{type}.revision_proposed"
      decided = "#{type}.revision_decided"
      proposal_only = target("proposal")
      result_only = target("result")
      both = target("both")
      metadata = target("metadata")
      explore = target("explore")
      target("neither")

      proposal_rule = route([proposal_only.id], [proposed])
      route([result_only.id], [decided])
      route([both.id], [proposed, decided])
      route([metadata.id], ["#{type}.updated"])
      route([explore.id], ["#{type}.exploration_requested"])

      a = register(context)
      assert_occurrence(proposed, "created", a)
      drain()
      first_proposal = assert_proposal("proposal")
      first_both = assert_proposal("both")
      refute_received {:post, _, _, _}

      confirm(context, a)
      assert_occurrence(decided, "confirmed", a)
      drain()
      a_version = version_text(type, a, 1)
      assert_patch(first_proposal, "已通过", a_version)
      assert_patch(first_both, "已通过", a_version)
      assert_result("result", a, "已通过", ["Version A" | a_version])
      assert_result("both", a, "已通过", ["Version A" | a_version])
      refute_received {:post, _, _, _}
      refute_received {:patch, _, _}

      proposal = %{
        id: a.id,
        base_revision_id: a.revision_id,
        statement: "Version B",
        request_id: "b"
      }

      assert {:ok, %{"revision_id" => revision}} =
               LegacyKnowledgeFixture.propose(context, proposal, audit())

      b = %{a | revision_id: revision}
      assert_occurrence(proposed, "corrected", b)
      drain()
      second_proposal = assert_proposal("proposal")
      second_both = assert_proposal("both")
      refute_received {:post, _, _, _}

      assert {:ok, _} =
               context.request_exploration(
                 Map.merge(b, %{question: "What changed?", request_id: "question"}),
                 audit()
               )

      assert_occurrence("#{type}.exploration_requested", "exploration_requested", b)
      drain()
      assert_receive {:post, "explore", _, _}
      refute_received {:post, _, _, _}

      assert {:ok, _} = Routing.toggle(proposal_rule.id, %{"enabled" => false})

      reject(context, conn, b)
      assert_occurrence(decided, "rejected", b)
      drain()
      b_version = version_text(type, b, 2)
      assert_patch(second_proposal, "已拒绝", b_version)
      assert_patch(second_both, "已拒绝", b_version)
      assert_result("result", b, "已拒绝", ["Version B" | b_version])
      assert_result("both", b, "已拒绝", ["Version B" | b_version])
      refute_received {:post, _, _, _}
      refute_received {:patch, _, _}

      assert {:ok, label} = RintoPMO.PropertyFixture.label("priority", "high")
      assert {:ok, _} = Labels.bind(type, a.id, {:id, label.id}, audit())
      assert {:ok, _} = Labels.unbind(type, a.id, label.id, audit())
      assert {:ok, _} = context.archive(%{ids: [a.id]}, audit())
      drain()
      for _ <- 1..3, do: assert_receive({:post, "metadata", _, _})
      refute_received {:post, _, _, _}
      refute_received {:patch, _, _}

      assert Enum.frequencies_by(Repo.all(Receipt), &{&1.type, &1.payload["change"]}) ==
               %{
                 {proposed, "created"} => 1,
                 {proposed, "corrected"} => 1,
                 {decided, "confirmed"} => 1,
                 {decided, "rejected"} => 1,
                 {"#{type}.exploration_requested", "exploration_requested"} => 1,
                 {"#{type}.updated", "label_bound"} => 1,
                 {"#{type}.updated", "label_unbound"} => 1,
                 {"#{type}.updated", "archived"} => 1
               }

      assert Repo.aggregate(ApprovalCard, :count) == 4
    end

    test "#{type}: delayed result-only delivery shows the reviewed version, not the latest" do
      context = @knowledge_context
      type = @type_under_review
      result_only = target("result")
      route([result_only.id], ["#{type}.revision_decided"])

      reviewed = register(context)
      confirm(context, reviewed)
      decision = receipt("#{type}.revision_decided")

      assert {:ok, %{"revision_id" => newer}} =
               LegacyKnowledgeFixture.propose(
                 context,
                 %{
                   id: reviewed.id,
                   base_revision_id: reviewed.revision_id,
                   statement: "Newer confirmed text",
                   request_id: "newer"
                 },
                 audit()
               )

      assert {:ok, %{status: "confirmed"}} =
               context.confirm(
                 %{
                   id: reviewed.id,
                   revision_id: newer,
                   expected_current_revision_id: reviewed.revision_id
                 },
                 audit()
               )

      route_receipt(decision)
      delivery = Repo.one!(Delivery)
      job = Repo.get!(Oban.Job, delivery.job_id)
      assert :ok = Deliver.perform(%{job | attempt: 1})

      assert assert_result("result", reviewed, "已通过", [
               "Version A" | version_text(type, reviewed, 1)
             ]) ==
               delivery.id

      refute Repo.exists?(ApprovalCard)
      refute_received {:patch, _, _}
    end
  end

  test "catalog exposes new subscriptions and rejects removed types", %{conn: conn} do
    %{"events" => events} = conn |> get("/api/v1/notifications/events") |> json_response(200)
    target = target("catalog")

    for type <- ~w(fact habit) do
      for suffix <-
            ~w(revision_proposed revision_decided updated exploration_requested resource_exploration_requested) do
        assert %{"source" => "pmo", "type" => "#{type}.#{suffix}"} in events
      end

      refute Enum.any?(events, &(&1["type"] == "#{type}.created"))

      assert {:error, :invalid_fields} =
               Routing.create(%{
                 "name" => "Removed subscription",
                 "enabled" => true,
                 "events" => ["#{type}.created"],
                 "target_ids" => [target.id]
               })
    end

    for type <- ~w(skill.created skill.updated skill.source_review_needed),
        do: assert(%{"source" => "pmo", "type" => type} in events)
  end

  test "a failed result POST does not prevent the original-card PATCH" do
    target = target("T")
    route([target.id], ~w(fact.revision_proposed fact.revision_decided))
    item = register(Facts)
    drain()
    original = assert_proposal("T")
    confirm(Facts, item)

    stub(fn
      conn, "POST", _ -> limited(conn)
      conn, "PATCH", body -> respond(conn, "PATCH", body)
    end)

    assert %{failure: 1} = drain()
    result_delivery = assert_result("T", item, "已通过")
    assert_patch(original, "已通过")
    assert %{outcome: "retry", reason: "temporary"} = Repo.get!(Delivery, result_delivery)
    assert %{state: "succeeded"} = Repo.get_by!(ApprovalCard, revision_id: item.revision_id)
  end

  test "overlapping rules and repeated receipts reserve only one POST while still pending" do
    t = target("T")
    for _ <- 1..2, do: route([t.id], ["fact.revision_proposed"])
    item = register(Facts)
    duplicate(receipt("fact.revision_proposed"))

    drain()
    assert_receive {:post, "T", first, _}
    refute_received {:post, _, _, _}
    assert [%{delivery_id: ^first, state: "delivered"}] = Repo.all(ApprovalCard)
    assert {:ok, %{reviewable: true}} = Facts.approval(item)
    assert Enum.count(Repo.all(Delivery), &(&1.reason == "approval_card_already_reserved")) == 3

    assert %{"processing" => %{"state" => "matched"}, "approval_sync" => nil} =
             report(receipt_by_delivery(first))
  end

  test "an in-flight original catches up when the result routes before its send receipt" do
    t = target("T")
    route([t.id], ["fact.revision_proposed"])
    item = register(Facts)
    candidate = receipt("fact.revision_proposed")

    stub(fn
      conn, "POST", %{"uuid" => uuid} ->
        confirm(Facts, item)
        result = receipt("fact.revision_decided")
        route_receipt(result)

        assert %{
                 "processing" => %{"state" => "no_match"},
                 "deliveries" => [],
                 "approval_sync" => %{
                   "decision" => "confirmed",
                   "revision_id" => revision,
                   "reason" => "no_original_card",
                   "cards" => []
                 }
               } = report(result)

        assert revision == item.revision_id
        sent(conn, message(uuid))

      conn, "PATCH", _body ->
        assert %{
                 "processing" => %{"state" => "approval_sync"},
                 "deliveries" => [],
                 "approval_sync" => %{
                   "reason" => nil,
                   "cards" => [%{"state" => "pending", "attempts" => 1}]
                 }
               } = report(receipt("fact.revision_decided"))

        respond(conn, "PATCH", %{})
    end)

    drain()
    assert_receive {:post, "T", delivery, _}
    original = message(delivery)
    assert_receive {:patch, ^original, terminal}
    assert Jason.encode!(terminal) =~ "已通过"
    assert %{reason: nil} = Repo.get!(ApprovalDecision, item.revision_id)
    assert [%{delivery_id: ^delivery, attempts: 1, state: "succeeded"}] = Repo.all(ApprovalCard)
    assert [%{action: "confirmed"}, %{action: "created"}] = Change.list(:fact, item.id)

    route_receipt(candidate)
    result = receipt("fact.revision_decided")

    assert %{
             "processing" => %{"state" => "approval_sync"},
             "deliveries" => [],
             "approval_sync" => %{
               "decision" => "confirmed",
               "revision_id" => revision,
               "reason" => nil,
               "cards" => [card]
             }
           } = report(result)

    assert revision == item.revision_id
    assert card == card_report(t.id, t.id, delivery, "succeeded", nil)
    duplicate(result)
    %{job_id: job_id} = Repo.get!(Delivery, delivery)
    assert :ok = Deliver.perform(%{Repo.get!(Oban.Job, job_id) | attempt: 2})
    drain()
    refute_received {:post, _, _, _}
    refute_received {:patch, _, _}
  end

  test "a definitively rate-limited POST keeps the UUID; an ambiguous POST is not repeated" do
    t = target("T")
    route([t.id], ["fact.revision_proposed"])
    item = register(Facts)
    route_receipt(receipt("fact.revision_proposed"))
    d = Repo.one!(Delivery)
    job = Repo.get!(Oban.Job, d.job_id)

    stub(fn conn, "POST", _ -> limited(conn) end)
    assert {:error, {:approval_post_retry, 120}} = Deliver.perform(%{job | attempt: 1})
    assert_receive {:post, "T", uuid, _}
    stub(fn conn, "POST", _ -> Req.Test.transport_error(conn, :timeout) end)
    assert :ok = Deliver.perform(%{job | attempt: 2})
    assert_receive {:post, "T", ^uuid, _}
    assert %{outcome: "unconfirmed", reason: "feishu_transport"} = Repo.get!(Delivery, d.id)
    assert :ok = Deliver.perform(%{job | attempt: 3})
    confirm(Facts, item)
    drain()
    assert %{reason: "no_original_card"} = Repo.get!(ApprovalDecision, item.revision_id)
    refute_received {:post, _, _, _}
    refute_received {:patch, _, _}
  end

  test "a reserved legacy Habit send retries with its original kind" do
    route([target("T").id], ["habit.revision_proposed"])
    item = register(Habits)
    route_receipt(receipt("habit.revision_proposed"))
    delivery = Repo.one!(Delivery)
    job = Repo.get!(Oban.Job, delivery.job_id)

    stub(fn conn, "POST", _ -> limited(conn) end)
    assert {:error, {:approval_post_retry, 120}} = Deliver.perform(%{job | attempt: 1})
    assert_receive {:post, "T", uuid, _}
    card = Repo.get_by!(ApprovalCard, revision_id: item.revision_id)
    Repo.update!(Ecto.Changeset.change(card, kind: "habit_confirm"))

    stub(&respond/3)
    assert :ok = Deliver.perform(%{job | attempt: 2})
    assert_receive {:post, "T", ^uuid, old_card}
    assert old_card["schema"] == nil

    assert [%{"actions" => [%{"value" => %{"kind" => "knowledge_confirm"}}]}] =
             Enum.filter(old_card["elements"], &(&1["tag"] == "action"))
  end

  test "Habit decision stays committed when its original card PATCH is rejected", %{conn: conn} do
    route([target("T").id], ["habit.revision_proposed", "habit.revision_decided"])
    item = register(Habits)
    drain()
    assert_receive {:post, "T", uuid, _}
    original = message(uuid)

    assert %{"status" => "rejected"} =
             conn
             |> post("/api/v1/habits/#{item.id}/revisions/#{item.revision_id}/reject", %{})
             |> json_response(200)

    stub(fn
      conn, "PATCH", _ -> Req.Test.json(conn, %{code: 230_011})
      conn, "POST", body -> respond(conn, "POST", body)
    end)

    drain()
    assert_receive {:patch, ^original, terminal}
    assert Jason.encode!(terminal) =~ "Version A"

    assert %{kind: "habit_review", state: "failed", reason: "feishu_rejected"} =
             Repo.get_by!(ApprovalCard, delivery_id: uuid)

    assert %{outcome: "succeeded", attempts: 1} = Repo.get!(Delivery, uuid)
    assert {:ok, %{status: "rejected", reviewable: false}} = Habits.approval(item)
    assert [%{action: "rejected"}, %{action: "created"}] = Change.list(:habit, item.id)
    result_delivery = assert_result("T", item, "已拒绝")
    assert %{outcome: "succeeded"} = Repo.get!(Delivery, result_delivery)
    refute_received {:post, _, _, _}
    refute_received {:patch, _, _}
  end

  test "receipt surfaces queued, retrying and stopped original-card sync" do
    {_item, card, job} = pending_patch()
    result = receipt("fact.revision_decided")
    logical = Repo.insert!(%Target{channel: "feishu", current: false, enabled: false}).id
    version = card.target_id
    Repo.update!(Ecto.Changeset.change(Repo.get!(Target, version), logical_id: logical))

    assert %{
             "processing" => %{"state" => "approval_sync"},
             "deliveries" => [],
             "approval_sync" => %{
               "cards" => [
                 %{
                   "target_id" => ^logical,
                   "version_id" => ^version,
                   "state" => "pending",
                   "attempts" => 0,
                   "next_attempt_at" => nil
                 }
               ]
             }
           } = report(result)

    stub(fn conn, "PATCH", _ -> limited(conn) end)
    assert %{failure: 1} = drain()
    original = card.message_id
    assert_receive {:patch, ^original, _}
    assert %{state: "retryable", scheduled_at: at} = Repo.get!(Oban.Job, job.id)

    assert %{
             "approval_sync" => %{
               "cards" => [
                 %{
                   "state" => "retrying",
                   "attempts" => 1,
                   "uncertain" => false,
                   "reason" => "feishu_rate_limited",
                   "next_attempt_at" => next
                 }
               ]
             }
           } = report(result)

    assert next == DateTime.to_iso8601(at)
    assert :ok = Oban.cancel_job(job.id)

    assert %{
             "approval_sync" => %{
               "cards" => [%{"state" => "stopped", "attempts" => 1, "next_attempt_at" => nil}]
             }
           } = report(result)
  end

  for field <- [:bot_id, :binding_version] do
    @binding_field field
    test "missing #{@binding_field} is diagnosed independently of revision reviewability" do
      t = target("T")
      route([t.id], ["fact.revision_proposed"])
      item = register(Facts)
      submitted = receipt("fact.revision_proposed")
      route_receipt(submitted)
      target = Repo.get!(Target, t.id)

      Repo.update!(Ecto.Changeset.change(target, [{@binding_field, nil}]))
      drain()
      assert [%{reason: "invalid_target_binding"}] = Repo.all(Delivery)
      assert {:ok, %{reviewable: true}} = Facts.approval(item)

      Repo.update!(
        Ecto.Changeset.change(target, [{@binding_field, Map.fetch!(target, @binding_field)}])
      )

      duplicate(submitted)
      confirm(Facts, item)
      drain()

      assert Enum.sort(Repo.all(from(d in Delivery, select: d.reason))) ==
               ["approval_not_reviewable", "invalid_target_binding"]

      refute_received {:post, _, _, _}
    end
  end

  test "an unresolvable decision has its own log reason, not no_original_card" do
    item = register(Facts)
    confirm(Facts, item)
    decision = receipt("fact.revision_decided")

    Repo.update!(
      Ecto.Changeset.change(decision,
        payload: Map.put(decision.payload, "revision_id", "invalid")
      )
    )

    log = capture_log(fn -> route_receipt(decision) end)
    assert log =~ "reason=invalid_decision_revision"
    refute log =~ "reason=no_original_card"
    assert %{"processing" => %{"state" => "no_match"}, "approval_sync" => nil} = report(decision)
  end

  test "429 honors Retry-After and ambiguous PATCH replay keeps identical terminal content",
       %{} do
    {item, card, job} = pending_patch()
    original = card.message_id
    stub(fn conn, "PATCH", _ -> limited(conn) end)
    error = {:error, {:approval_patch_retry, 120, 1}}
    assert ^error = SyncApprovalCard.perform(%{job | attempt: 1})

    assert SyncApprovalCard.backoff(%{
             job
             | attempt: 1,
               unsaved_error: %{reason: %Oban.PerformError{reason: error}}
           }) >= 120

    assert_receive {:patch, ^original, terminal}
    assert %{state: "retry", reason: "feishu_rate_limited"} = Repo.get!(ApprovalCard, card.id)
    assert :ok = SyncApprovalCard.perform(%{job | attempt: 1})
    refute_received {:patch, _, _}

    stub(fn conn, "PATCH", _ -> Req.Test.transport_error(conn, :closed) end)
    assert {:error, {:approval_patch_retry, 0, 2}} = SyncApprovalCard.perform(%{job | attempt: 2})
    assert_receive {:patch, ^original, ^terminal}
    stub(&respond/3)
    assert :ok = SyncApprovalCard.perform(%{job | attempt: 3})
    assert_receive {:patch, ^original, ^terminal}
    assert :ok = SyncApprovalCard.perform(%{job | attempt: 4})
    assert %{attempts: 3, state: "succeeded", reason: nil} = Repo.get!(ApprovalCard, card.id)
    assert_stable_decision(item, card)
  end

  test "a worker interrupted after PATCH can replay but cannot replace the original message" do
    {item, card, job} = pending_patch()
    original = card.message_id
    stub(fn _conn, "PATCH", _ -> exit(:missing_response) end)

    assert catch_exit(SyncApprovalCard.perform(%{job | attempt: 1})) == :missing_response
    assert_receive {:patch, ^original, terminal}
    assert %{state: "patching", attempts: 1} = Repo.get!(ApprovalCard, card.id)

    stub(&respond/3)
    assert :ok = SyncApprovalCard.perform(%{job | attempt: 2})
    assert_receive {:patch, ^original, ^terminal}
    assert %{state: "succeeded", attempts: 2} = Repo.get!(ApprovalCard, card.id)
    assert_stable_decision(item, card)
  end

  test "five timeouts end as unconfirmed without changing the original receipt or decision" do
    {item, card, job} = pending_patch()
    original = card.message_id
    stub(fn conn, "PATCH", _ -> Req.Test.transport_error(conn, :timeout) end)

    for attempt <- 1..4 do
      assert {:error, {:approval_patch_retry, 0, ^attempt}} =
               SyncApprovalCard.perform(%{job | attempt: attempt})

      assert_receive {:patch, ^original, _}
    end

    assert :ok = SyncApprovalCard.perform(%{job | attempt: 5})
    assert_receive {:patch, ^original, _}
    assert :ok = SyncApprovalCard.perform(%{job | attempt: 6})

    assert %{attempts: 5, state: "unconfirmed", reason: "retry_exhausted:feishu_transport"} =
             Repo.get!(ApprovalCard, card.id)

    assert_stable_decision(item, card)

    assert %{
             "approval_sync" => %{
               "cards" => [%{"state" => "unconfirmed", "attempts" => 5, "uncertain" => true}]
             }
           } = report(receipt("fact.revision_decided"))
  end

  for {code, reason} <- [
        {230_011, "feishu_message_recalled"},
        {230_031, "feishu_message_expired"}
      ] do
    @code code
    @reason reason
    test "permanent Feishu message error #{code} terminates immediately" do
      {item, card, job} = pending_patch()
      original = card.message_id

      stub(fn conn, "PATCH", _ ->
        conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{code: @code})
      end)

      assert :ok = SyncApprovalCard.perform(%{job | attempt: 1})
      assert_receive {:patch, ^original, _}
      assert :ok = SyncApprovalCard.perform(%{job | attempt: 2})
      assert %{attempts: 1, state: "failed", reason: @reason} = Repo.get!(ApprovalCard, card.id)
      assert_stable_decision(item, card)
    end
  end

  test "verified legacy Habit attempts resolve the exact sequence; missing IDs are not adopted" do
    good = target("good")
    missing = target("missing")
    route([good.id, missing.id], ["habit.revision_proposed"])
    item = register(Habits)
    drain()
    assert_receive {:post, "good", old_delivery, _card}
    assert_receive {:post, "missing", missing_delivery, _}
    Repo.delete_all(ApprovalCard)
    candidate = receipt("habit.revision_proposed")
    legacy_payload = Map.take(candidate.payload, ~w(resource_id change content_seq))
    legacy_payload = Map.put(legacy_payload, "confirmation", %{"expected_content_seq" => 1})
    legacy_receipt = Repo.update!(Ecto.Changeset.change(candidate, payload: legacy_payload))

    assert {:ok, %{elements: [_, %{actions: [%{value: value}]}]}} =
             KnowledgeCard.render(legacy_receipt, old_delivery)

    Repo.update!(Ecto.Changeset.change(legacy_receipt, type: "habit.created"))
    attempt = Repo.get_by!(Attempt, delivery_id: missing_delivery)
    Repo.update!(Ecto.Changeset.change(attempt, detail: %{"http_status" => 200}))
    original = message(old_delivery)

    assert %{type: "error"} =
             KnowledgeApproval.handle(good.bot_id, %{"message_id" => "forged", "value" => value})

    assert %{type: "success"} =
             KnowledgeApproval.handle(good.bot_id, %{"message_id" => original, "value" => value})

    result = receipt("habit.revision_decided")

    result_payload =
      result.payload
      |> Map.delete("revision_id")
      |> Map.delete("content_seq")
      |> Map.put("expected_content_seq", 1)

    Repo.update!(Ecto.Changeset.change(result, payload: result_payload))

    drain()
    assert_receive {:patch, ^original, body}
    assert Jason.encode!(body) =~ item.revision_id

    assert [%{legacy: true, kind: "habit_confirm", state: "succeeded", message_id: ^original}] =
             Repo.all(ApprovalCard)

    refute_received {:patch, _, _}
    refute_received {:post, _, _, _}
  end

  defp report(receipt) do
    assert {:ok, internal} = EventBus.lookup({receipt.source, receipt.event_id})

    http =
      build_conn()
      |> authenticate()
      |> get("/api/v1/notifications/receipts/#{receipt.id}")
      |> json_response(200)

    assert http == internal |> Jason.encode!() |> Jason.decode!()
    http
  end

  defp receipt_by_delivery(delivery_id) do
    Repo.one!(
      from(d in Delivery,
        join: i in RintoPMO.EventBus.Instance,
        on: i.id == d.instance_id,
        join: r in Receipt,
        on: r.id == i.receipt_id,
        where: d.id == ^delivery_id,
        select: r
      )
    )
  end

  defp assert_mixed_report(result, item, hook, feishu, [{t1, d1}, {t2, d2}]) do
    assert %{
             "processing" => %{"state" => "matched"},
             "deliveries" => deliveries,
             "approval_sync" => %{
               "decision" => "rejected",
               "revision_id" => revision,
               "reason" => nil,
               "cards" => cards
             }
           } = report(result)

    assert revision == item.revision_id

    assert Enum.sort(Enum.map(deliveries, &{&1["channel"], &1["target_id"], &1["state"]})) ==
             [{"feishu", feishu, "succeeded"}, {"webhook", hook, "succeeded"}]

    expected = [
      card_report(t1.id, t1.id, d1, "succeeded", nil),
      card_report(t2.id, t2.id, d2, "failed", "target_revoked")
    ]

    assert cards == Enum.sort_by(expected, & &1["version_id"])
  end

  defp card_report(target, version, delivery, state, reason) do
    %{
      "target_id" => target,
      "version_id" => version,
      "delivery_id" => delivery,
      "message_id" => message(delivery),
      "state" => state,
      "attempts" => 1,
      "uncertain" => false,
      "reason" => reason,
      "next_attempt_at" => nil
    }
  end

  defp pending_patch do
    route([target("T").id], ["fact.revision_proposed"])
    item = register(Facts)
    drain()
    assert_receive {:post, "T", _, _}
    confirm(Facts, item)
    route_receipt(receipt("fact.revision_decided"))
    card = Repo.one!(ApprovalCard)
    {item, card, Repo.get!(Oban.Job, card.job_id)}
  end

  defp assert_stable_decision(item, card) do
    assert [%{action: "confirmed"}, %{action: "created"}] = Change.list(:fact, item.id)
    assert %{outcome: "succeeded", attempts: 1} = Repo.get!(Delivery, card.delivery_id)
    attempt = Repo.get_by!(Attempt, delivery_id: card.delivery_id)
    assert attempt.detail["message_id"] == card.message_id
    refute_received {:post, _, _, _}
    refute_received {:patch, _, _}
  end

  defp register(module) do
    creator = insert(:multica_agent)
    input = %{subject: "Approval", statement: "Version A", request_id: Ecto.UUID.generate()}

    assert {:ok, %{"pending_revision_id" => revision} = result} =
             LegacyKnowledgeFixture.register(module, input, %{
               actor_id: creator.id,
               channel: "mcp"
             })

    %{id: result["fact_id"] || result["habit_id"], revision_id: revision}
  end

  defp confirm(module, item) do
    assert {:ok, %{status: "confirmed"}} =
             module.confirm(Map.put(item, :expected_current_revision_id, nil), audit())
  end

  defp reject(Habits, _conn, item) do
    assert {:ok, %{status: "rejected"}} = Habits.reject(item, audit())
  end

  defp reject(Facts, conn, item) do
    assert %{"status" => "rejected"} =
             conn
             |> post("/api/v1/facts/#{item.id}/reject", Map.take(item, [:revision_id]))
             |> json_response(200)
  end

  defp replay_rejection(Habits, conn, item), do: reject(Habits, conn, item)

  defp replay_rejection(Facts, conn, item) do
    assert %{"status" => "already_processed"} =
             conn
             |> post("/api/v1/facts/#{item.id}/reject", Map.take(item, [:revision_id]))
             |> json_response(200)
  end

  defp assert_next_pending(context, item, target, old_deliveries, type) do
    proposal = %{
      id: item.id,
      subject: "Approval",
      base_revision_id: nil,
      statement: "B after rejection",
      request_id: "b"
    }

    assert {:ok, %{"revision_id" => b}} =
             LegacyKnowledgeFixture.propose(context, proposal, audit())

    route([target.id], ["#{type}.revision_proposed"])
    drain()
    assert_receive {:post, "T1", b_delivery, card}
    assert b_delivery not in old_deliveries
    assert card["config"]["update_multi"]
    assert {:ok, %{reviewable: true}} = context.approval(%{item | revision_id: b})
    refute_received {:patch, _, _}
  end

  defp audit, do: %{actor_id: nil, channel: "http_api"}

  defp target(name) do
    bot =
      Repo.insert!(%Bot{
        name: name,
        app_id: name,
        secret: "test-only",
        secret_plaintext: true,
        open_id: name,
        state: "ready",
        brand: "feishu",
        binding_version: 1
      })

    {:ok, target} = Targets.register(%{"channel" => "feishu", "bot_id" => bot.id})
    target
  end

  defp invalidate(target, :disable),
    do: Repo.update!(Ecto.Changeset.change(Repo.get!(Target, target.id), enabled: false))

  defp invalidate(target, :rebind) do
    bot =
      Repo.update!(
        Ecto.Changeset.change(Repo.get!(Bot, target.bot_id),
          binding_version: 2,
          open_id: "changed"
        )
      )

    assert {:ok, %{version_id: id}} =
             Targets.register(%{"channel" => "feishu", "bot_id" => bot.id})

    refute id == target.id
  end

  defp route(ids, types) do
    assert {:ok, rule} =
             Routing.create(%{
               "name" => Ecto.UUID.generate(),
               "target_ids" => ids,
               "events" => types,
               "enabled" => true
             })

    rule
  end

  defp assert_occurrence(type, change, %{id: id, revision_id: revision}) do
    assert %Receipt{
             source: "pmo",
             payload: %{"resource_id" => ^id, "revision_id" => ^revision} = payload
           } =
             Repo.one!(
               from(r in Receipt, where: r.type == ^type and r.payload["change"] == ^change)
             )

    if String.ends_with?(type, ".revision_proposed") do
      assert %{
               "pending_revision_id" => ^revision,
               "confirmation" => %{"revision_id" => ^revision}
             } = payload
    end
  end

  defp assert_proposal(target) do
    assert_receive {:post, ^target, delivery, card}
    assert Jason.encode!(card) =~ "审批通过"
    message(delivery)
  end

  defp version_text(:fact, _item, _seq), do: []
  defp version_text(:habit, item, seq), do: ["代次 #{seq} · 修订 #{item.revision_id}"]

  defp assert_patch(message, status, texts \\ []) do
    assert_receive {:patch, ^message, card}
    encoded = Jason.encode!(card)
    for text <- [status | texts], do: assert(encoded =~ text)
    refute encoded =~ ~s("callback")
  end

  defp assert_result(target, item, status, texts \\ []) do
    assert_receive {:post, ^target, delivery, card}
    encoded = Jason.encode!(card)
    for text <- [status, item.id, item.revision_id | texts], do: assert(encoded =~ text)
    refute encoded =~ ~s("button")
    refute encoded =~ ~s("callback")
    refute Repo.get_by(ApprovalCard, delivery_id: delivery)
    delivery
  end

  defp webhook do
    parent = self()

    plug = fn conn, _ ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:webhook, Jason.decode!(body)})
      Plug.Conn.send_resp(conn, 204, "")
    end

    pid = start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    {:ok, hook} =
      Targets.register(%{
        "channel" => "webhook",
        "name" => "local test",
        "destination_url" => "http://127.0.0.1:#{port}/result"
      })

    hook.id
  end

  defp duplicate(receipt) do
    assert {:ok, :ok} =
             Repo.transact(fn ->
               with :ok <-
                      EventBus.record_knowledge(
                        Ecto.UUID.generate(),
                        receipt.type,
                        receipt.payload
                      ),
                    do: {:ok, :ok}
             end)
  end

  defp route_receipt(receipt),
    do: assert(:ok = ProcessEvent.perform(Repo.get!(Oban.Job, receipt.job_id)))

  defp receipt(type), do: Repo.one!(from(r in Receipt, where: r.type == ^type))
  defp drain, do: Oban.drain_queue(queue: :default, with_recursion: true)
  defp message(uuid), do: "msg-" <> uuid

  defp stub(respond) do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(body)

      case {conn.method, conn.path_info} do
        {"POST", ["open-apis", "auth" | _]} ->
          Req.Test.json(conn, %{code: 0, tenant_access_token: "test-token", expire: 7200})

        {"POST", ["open-apis", "im", "v1", "messages"]} ->
          send(parent, {:post, body["receive_id"], body["uuid"], Jason.decode!(body["content"])})
          respond.(conn, "POST", body)

        {"PATCH", ["open-apis", "im", "v1", "messages", id]} ->
          send(parent, {:patch, id, Jason.decode!(body["content"])})
          respond.(conn, "PATCH", body)
      end
    end)
  end

  defp limited(conn),
    do:
      conn
      |> Plug.Conn.put_status(429)
      |> Plug.Conn.put_resp_header("retry-after", "120")
      |> Req.Test.json(%{})

  defp sent(conn, message), do: Req.Test.json(conn, %{code: 0, data: %{message_id: message}})
  defp respond(conn, "POST", %{"uuid" => uuid}), do: sent(conn, message(uuid))
  defp respond(conn, "PATCH", _), do: Req.Test.json(conn, %{code: 0})
end
