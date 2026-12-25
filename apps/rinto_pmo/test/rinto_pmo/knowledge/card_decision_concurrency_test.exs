defmodule RintoPMO.Knowledge.CardDecisionConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox

  alias RintoPMO.EventBus.{
    ApprovalCard,
    Attempt,
    Delivery,
    Instance,
    KnowledgeApproval,
    KnowledgeCard,
    Receipt,
    Target,
    Targets
  }

  alias RintoPMO.Knowledge.{Change, Fact, FactRevision, Facts, Habits}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Notify.{Bot, Onboarding, Retirement}
  alias RintoPMO.Repo

  for mode <- [:legacy, :revision] do
    @mode mode
    test "#{mode}: revocation commits before an admitted card can decide" do
      card = fixture(@mode)

      {:ok, callback} =
        db(fn ->
          Repo.transact(fn ->
            assert {:ok, %{state: "needs_binding"}} = Onboarding.revoke_binding(card.bot, 1)
            {callback, pid} = contender(fn -> KnowledgeApproval.handle(card.bot, card.input) end)
            assert_waiting(pid, backend_pid())
            {:ok, callback}
          end)
        end)

      assert %{type: "error"} = Task.await(callback)

      db(fn ->
        assert %{current_revision_id: nil, pending_revision_id: pending} =
                 Repo.get!(Fact, card.id)

        assert pending == card.revision
        assert %{reviewed_at: nil, status: :pending} = Repo.get!(FactRevision, card.revision)
        assert [%{action: "created"}] = Change.list(:habit, card.id)
        refute Repo.exists?(decision_receipts(card.id))
      end)
    end
  end

  test "revocation waits for the decision and commits before response authorization" do
    card = fixture(:revision)
    parent = self()

    {:ok, {callback, revoke}} =
      db(fn ->
        Repo.transact(fn ->
          assert Repo.one!(from f in Fact, where: f.id == ^card.id, lock: "FOR UPDATE")

          {callback, card_backend} =
            contender(fn ->
              with_commit_barrier(parent, fn -> KnowledgeApproval.handle(card.bot, card.input) end)
            end)

          assert_waiting(card_backend, backend_pid())
          {revoke, revoke_backend} = contender(fn -> Onboarding.revoke_binding(card.bot, 1) end)
          assert_waiting(revoke_backend, card_backend)
          {:ok, {callback, revoke}}
        end)
      end)

    assert_receive {:decision_committed, pid}, 5_000
    assert pid == callback.pid
    assert {:ok, %{state: "needs_binding"}} = Task.await(revoke)
    send(pid, :resume_card_response)

    assert %{type: "success", content: "操作已提交；当前无法查看详情。"} = Task.await(callback)

    db(fn ->
      assert %{current_revision_id: revision, pending_revision_id: nil} = Repo.get!(Fact, card.id)
      assert revision == card.revision
      assert [%{action: "confirmed"}, %{action: "created"}] = Change.list(:habit, card.id)
      assert Repo.aggregate(decision_receipts(card.id), :count) == 1
      assert %{type: "error"} = KnowledgeApproval.handle(card.bot, card.input)
      assert Repo.aggregate(decision_receipts(card.id), :count) == 1
    end)
  end

  for condition <- [:disabled_target, :old_binding, :retired_bot] do
    @condition condition
    test "#{condition} commits before the original Habit callback locks its route" do
      card = fixture(:revision)

      {:ok, callback} =
        db(fn ->
          Repo.transact(fn ->
            change_route(card, @condition)
            {callback, pid} = contender(fn -> KnowledgeApproval.handle(card.bot, card.input) end)
            assert_waiting(pid, backend_pid())
            {:ok, callback}
          end)
        end)

      assert %{type: "error"} = Task.await(callback)

      db(fn ->
        revision = card.revision

        assert %{current_revision_id: nil, pending_revision_id: ^revision} =
                 Repo.get!(Fact, card.id)

        assert %{reviewed_at: nil, status: :pending} = Repo.get!(FactRevision, revision)
        assert [%{action: "created"}] = Change.list(:habit, card.id)
        refute Repo.exists?(decision_receipts(card.id))
      end)
    end
  end

  test "three-button Fact retains its original successful delivery even with a stale target" do
    card = fixture(:fact)

    db(fn ->
      change_route(card, :old_binding)
      change_route(card, :disabled_target)
      refute Repo.exists?(from c in ApprovalCard, where: c.delivery_id == ^card.delivery)

      assert %{type: "error"} =
               KnowledgeApproval.handle(card.bot, %{card.input | "message_id" => "wrong"})

      refute Repo.exists?(decision_receipts(card.id))
      assert %{type: "success"} = KnowledgeApproval.handle(card.bot, card.input)
      revision = card.revision

      assert %{current_revision_id: ^revision, pending_revision_id: nil} =
               Repo.get!(Fact, card.id)

      assert [%{action: "confirmed"}, %{action: "created"}] = Change.list(:fact, card.id)
      assert Repo.aggregate(decision_receipts(card.id), :count) == 1
    end)
  end

  defp change_route(card, :retired_bot) do
    assert {:ok, :deleted} = Retirement.delete(card.bot)
  end

  defp change_route(card, condition) do
    fields =
      case condition do
        :disabled_target -> [enabled: false]
        :old_binding -> [binding_version: 2, current: false]
      end

    assert {1, _} = Repo.update_all(from(t in Target, where: t.id == ^card.target), set: fields)
  end

  defp fixture(mode) do
    card =
      db(fn ->
        key = Ecto.UUID.generate()
        now = DateTime.utc_now()
        owner = if mode != :legacy, do: insert(:human_profile)
        agent = insert(:multica_agent)
        {type, context} = if mode == :fact, do: {:fact, Facts}, else: {:habit, Habits}
        id_key = "#{type}_id"

        assert {:ok, %{^id_key => id, "pending_revision_id" => revision}} =
                 LegacyKnowledgeFixture.register(
                   context,
                   %{subject: "Synthetic", statement: "Synthetic candidate", request_id: key},
                   %{actor_id: agent.id, channel: "mcp"}
                 )

        event_type = "#{type}.revision_proposed"
        event = Repo.one!(from r in receipts(id), where: r.type == ^event_type)

        bot =
          Repo.insert!(%Bot{
            name: "Synthetic approval",
            app_id: "cli_#{key}",
            secret: "test-bot-secret",
            secret_plaintext: true,
            open_id: "test-recipient",
            state: "ready",
            brand: "feishu",
            binding_version: 1
          })

        {:ok, %{id: target}} = Targets.register(%{"channel" => "feishu", "bot_id" => bot.id})

        instance =
          Repo.insert!(%Instance{receipt_id: event.id, triggered_at: now, result: "matched"})

        delivery =
          Repo.insert!(%Delivery{
            instance_id: instance.id,
            target_id: target,
            channel: "feishu",
            attempts: 1,
            outcome: "succeeded"
          })

        message = "om_#{key}"

        Repo.insert!(%Attempt{
          delivery_id: delivery.id,
          number: 1,
          started_at: now,
          finished_at: now,
          state: "succeeded",
          detail: %{"message_id" => message}
        })

        value =
          case mode do
            :fact ->
              %{"kind" => "fact_card_action", "action" => "confirm"}

            :legacy ->
              assert {:ok, :habit_confirm, params} = KnowledgeCard.action(event)
              %{"kind" => "knowledge_confirm", "operation" => "habit_confirm", "params" => params}

            :revision ->
              Repo.insert!(%ApprovalCard{
                resource_type: "habit",
                resource_id: id,
                revision_id: revision,
                target_id: target,
                delivery_id: delivery.id,
                bot_id: bot.id,
                binding_version: 1,
                kind: "habit_review",
                message_id: message,
                state: "delivered"
              })

              %{"kind" => "habit_card_action", "action" => "confirm"}
          end

        %{
          bot: bot.id,
          target: target,
          id: id,
          revision: revision,
          request: key,
          owner: owner,
          agent: agent,
          instance: instance,
          delivery: delivery.id,
          input: %{"message_id" => message, "value" => Map.put(value, "delivery_id", delivery.id)}
        }
      end)

    on_exit(fn -> db(fn -> cleanup(card) end) end)
    card
  end

  defp cleanup(card) do
    Repo.delete_all(from c in ApprovalCard, where: c.delivery_id == ^card.delivery)
    Repo.delete_all(from a in Attempt, where: a.delivery_id == ^card.delivery)
    Repo.delete!(Repo.get!(Delivery, card.delivery))
    Repo.delete!(card.instance)
    jobs = Repo.all(from r in receipts(card.id), select: r.job_id)
    Repo.delete_all(receipts(card.id))

    Repo.delete_all(
      from j in Oban.Job,
        where: j.id in ^jobs or fragment("?->>'revision_id' = ?", j.args, ^card.revision)
    )

    Repo.delete_all(
      from c in "knowledge_changes", where: c.resource_id == ^Ecto.UUID.dump!(card.id)
    )

    Repo.delete_all(from r in "knowledge_requests", where: r.request_id == ^card.request)

    Repo.update_all(from(f in Fact, where: f.id == ^card.id),
      set: [current_revision_id: nil, pending_revision_id: nil]
    )

    fact = Repo.get!(Fact, card.id)
    fact_rev = Repo.get!(FactRevision, card.revision)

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

    Repo.delete!(Repo.get!(Target, card.target))
    Repo.delete!(Repo.get!(Bot, card.bot))
    Repo.delete!(card.agent)
    if card.owner, do: Repo.delete!(card.owner)
  end

  defp receipts(id),
    do: from(r in Receipt, where: fragment("?->>'resource_id' = ?", r.payload, ^id))

  defp decision_receipts(id),
    do:
      from(r in receipts(id),
        where: r.type in ["habit.revision_decided", "fact.revision_decided"]
      )

  defp with_commit_barrier(parent, callback) do
    key = {__MODULE__, self()}
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(key, event, &__MODULE__.pause_after_commit/4, {self(), parent})

    try do
      callback.()
    after
      :telemetry.detach(key)
    end
  end

  def pause_after_commit(_, _, %{query: "commit", result: {:ok, _}}, {pid, parent})
      when pid == self() do
    send(parent, {:decision_committed, pid})

    receive do
      :resume_card_response -> :ok
    after
      10_000 -> raise "Timed out waiting to reauthorize the committed card"
    end
  end

  def pause_after_commit(_, _, _, _), do: :ok

  defp contender(fun) do
    parent = self()

    task =
      Task.async(fn ->
        db(fn ->
          send(parent, {:backend, self(), backend_pid()})
          fun.()
        end)
      end)

    assert_receive {:backend, process, pid} when process == task.pid, 2_000
    {task, pid}
  end

  defp backend_pid do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp assert_waiting(pid, blocker),
    do: assert(waiting?(pid, blocker, System.monotonic_time(:millisecond) + 2_000))

  defp waiting?(pid, blocker, deadline) do
    case Repo.query!("SELECT $2::int = ANY(pg_blocking_pids($1::int))", [pid, blocker]) do
      %{rows: [[true]]} -> true
      _ -> System.monotonic_time(:millisecond) < deadline and waiting?(pid, blocker, deadline)
    end
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
