defmodule RintoPMOWeb.V1.KnowledgeApprovalTest do
  use RintoPMOWeb.MCPHelpers, async: false
  import Ecto.Query
  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.{ApprovalSidecar, EventBus, Notify, Repo}

  alias RintoPMO.EventBus.{
    ApprovalCard,
    ApprovalDecision,
    Attempt,
    Delivery,
    KnowledgeApproval,
    KnowledgeCard,
    Receipt,
    Routing,
    Target,
    Targets
  }

  alias RintoPMO.Knowledge.{
    Change,
    Fact,
    FactExploration,
    Facts,
    HabitManagement,
    Habits,
    Labels,
    SkillRevisions,
    Skills
  }

  alias RintoPMO.LegacyKnowledgeFixture

  alias RintoPMO.Notify.Bot

  @secret "test-only-bot-secret"

  setup do
    prior = Application.fetch_env(:rinto_pmo, Notify)

    on_exit(fn ->
      case prior do
        {:ok, value} -> Application.put_env(:rinto_pmo, Notify, value)
        :error -> Application.delete_env(:rinto_pmo, Notify)
      end
    end)

    {app_id, sidecar} = ApprovalSidecar.listen()

    Application.put_env(:rinto_pmo, Notify,
      req_options: [plug: {Req.Test, __MODULE__}],
      approval_script: ApprovalSidecar.script(:approval)
    )

    Req.Test.set_req_test_to_shared()
    parent = self()
    Req.Test.stub(__MODULE__, &fake_feishu(&1, parent))

    bot =
      Repo.insert!(%Bot{
        name: "Fake knowledge bot",
        app_id: app_id,
        secret: @secret,
        secret_plaintext: true,
        open_id: "test-recipient",
        state: "ready",
        brand: "feishu",
        binding_version: 1
      })

    {:ok, %{id: target}} = Targets.register(%{"channel" => "feishu", "bot_id" => bot.id})

    events =
      ~w(habit.revision_proposed habit.updated fact.revision_proposed fact.updated skill.created skill.updated)

    for event <- events, do: assert(%{type: event, source: "pmo"} in Routing.events())

    {:ok, _rule} =
      Routing.create(%{
        "name" => "Fake knowledge rule",
        "target_ids" => [target],
        "events" => events,
        "enabled" => true
      })

    %{bot: bot, sidecar: sidecar, target_id: target}
  end

  for type <- [:habit, :fact, :skill] do
    @type_under_test type
    test "#{type}: real bus delivery and exact, receipt-backed confirmation",
         %{bot: bot} = context do
      socket = start_listener(context)
      kind = @type_under_test
      id = register(kind, context.current_actor)
      receipt = get_created(kind)
      assert receipt.payload["resource_id"] == id
      assert is_integer(receipt.job_id)
      assert %{success: 2} = drain()
      assert_receive {:card, delivery, candidate}

      button = confirmation_button(kind, candidate, receipt, delivery)
      assert button["kind"] == "knowledge_confirm"
      assert button["operation"] == "#{kind}_confirm"
      assert button["delivery_id"] == delivery
      assert button["params"]["id"] == id

      body = Map.delete(button["params"], "id")
      path = "/api/v1/#{kind}s/#{id}/confirm"

      assert %{"error" => "unauthorized"} =
               post(valid_proof(delivery), path, body) |> json_response(401)

      assert %{"type" => "error"} = click(socket, "wrong-message", button)

      assert %{"type" => "error"} =
               click(
                 socket,
                 message(delivery),
                 put_in(button, ["params", "id"], Ecto.UUID.generate())
               )

      assert Repo.aggregate(Receipt, :count) == 1
      assert %{"type" => "success"} = click(socket, message(delivery), button)
      assert %{"type" => "info"} = click(socket, message(delivery), button)
      assert Repo.aggregate(Receipt, :count) == 2

      query = "/api/v1/knowledge-library?tab=#{kind}&id=#{id}"

      assert %{
               "changes" => [
                 %{
                   "action" => "confirmed",
                   "channel" => "feishu_bot",
                   "channel_subject" => bot_id,
                   "operator_id" => nil
                 }
                 | _
               ]
             } =
               get(authenticate(build_conn()), query) |> json_response(200)

      assert bot_id == bot.id

      assert %{success: 2} = drain()
      result = assert_confirmation(kind, delivery, receipt)
      assert_terminal_preview(kind, result)
      assert_no_evidence_leak(kind, result)

      for card <- [candidate, result] do
        refute String.contains?(Jason.encode!(card), [@secret, "tenant-token"])
      end

      assert_candidate_preview(kind, candidate)
      assert_next_approval(kind, id, receipt, delivery, button, socket, context.current_actor)

      refute String.contains?(Jason.encode!(receipt.payload), [
               "sensitive body",
               "sensitive evidence"
             ])
    end
  end

  test "queued, no-longer-reviewable Fact revisions do not send; the protected read still resolves them",
       %{current_actor: actor} do
    id = register(:fact)
    audit = %{actor_id: actor.id, channel: "http"}
    a = get_created(:fact).payload["revision_id"]

    assert {:ok, _} =
             Facts.confirm(%{id: id, revision_id: a, expected_current_revision_id: nil}, audit)

    proposal = %{id: id, base_revision_id: a, statement: "First correction", request_id: "b"}
    assert {:ok, %{"revision_id" => b}} = LegacyKnowledgeFixture.propose(Facts, proposal, audit)

    assert {:ok, %{"revision_id" => latest}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{proposal | statement: "Newer correction", request_id: "latest"},
               audit
             )

    drain()
    assert_receive {:card, _, newest}
    assert notice_targets(newest) == %{"fact" => id, "review" => latest}
    assert [_, _, _] = fact_buttons(newest)
    refute_received {:card, _, _}
    refute_received {:patch, _, _}
    assert %{reason: "no_original_card"} = Repo.get!(ApprovalDecision, a)

    approval = "/api/v1/facts/#{id}/revisions/#{b}/approval"
    assert %{"error" => "unauthorized"} = get(build_conn(), approval) |> json_response(401)

    assert %{
             "classification" => "superseded",
             "current_revision_id" => ^a,
             "pending_revision_id" => ^latest,
             "reviewable" => false
           } = get(authenticate(build_conn()), approval) |> json_response(200)

    assert %{"error" => "fact_revision_conflict"} =
             post(authenticate(build_conn()), "/api/v1/facts/#{id}/confirm", %{
               revision_id: b,
               expected_current_revision_id: a
             })
             |> json_response(409)
  end

  test "ordinary Skill updates send a detail link without approval controls or body", %{
    current_actor: actor
  } do
    assert {:ok, %{id: id}} =
             SkillRevisions.create(
               %{name: "对账助手", summary: "核对月末余额", body: "正文专用标记"},
               mcp_audit(actor)
             )

    assert %{success: 2} = drain()
    assert_receive {:card, _, card}
    assert [name, summary, button] = card["body"]["elements"]
    assert name["text"]["content"] == "对账助手"
    assert summary["text"]["content"] == "核对月末余额"
    assert button["text"]["content"] == "查看详情"
    assert [%{"type" => "open_url", "default_url" => url}] = button["behaviors"]
    assert url == "https://pmo.example.test:8443/skills/#{id}"
    refute String.contains?(Jason.encode!(card), ["callback", "正文专用标记", "revision_created"])
  end

  test "an absent Skill rejects delivery without posting a fallback card" do
    payload = %{"resource_id" => UUIDv7.generate(), "change" => "revision_created"}

    assert {:ok, :recorded} =
             Repo.transact(fn ->
               :ok = EventBus.record_knowledge(Ecto.UUID.generate(), "skill.updated", payload)
               {:ok, :recorded}
             end)

    drain()
    assert %Delivery{outcome: "failed", reason: "rejected"} = Repo.one!(Delivery)
    refute_received {:card, _, _}
  end

  test "clicking a delivered skill card after an edit does not approve its replacement",
       context do
    port = start_listener(context)
    id = register(:skill, context.current_actor)
    drain()
    assert_receive {:card, delivery, card}

    assert {:ok, %{content_seq: 2, approved: false}} =
             Skills.update(
               %{
                 id: id,
                 name: "name",
                 body: "v2",
                 sources: [],
                 expected_content_seq: 1
               },
               mcp_audit(context.current_actor)
             )

    assert %{"type" => "warning", "content" => "此版本无法确认，请刷新知识库后重新核对。"} =
             click(port, message(delivery), action(card))

    assert %{"detail" => %{"approved" => false, "content_seq" => 2}} =
             get(authenticate(build_conn()), "/api/v1/knowledge-library?tab=skill&id=#{id}")
             |> json_response(200)

    assert Repo.aggregate(Receipt, :count) == 2

    assert %{success: 2} = drain()
    assert_receive {:card, edited_delivery, edited}
    button = action(edited)
    assert %{"operation" => "skill_confirm", "params" => %{"expected_content_seq" => 2}} = button

    assert %{"type" => "success"} = click(port, message(edited_delivery), button)
    assert %{success: 2} = drain()
    assert_receive {:card, _, confirmed}
    assert [name, link] = confirmed["body"]["elements"]
    assert name["text"]["content"] == "name"
    assert [%{"type" => "open_url"}] = link["behaviors"]
    refute action(confirmed)
  end

  defp start_listener(%{bot: bot, sidecar: sidecar}) do
    ApprovalSidecar.start()
    {socket, config} = ApprovalSidecar.accept(sidecar)
    assert config == %{"app_id" => bot.app_id, "brand" => bot.brand, "secret" => @secret}
    socket
  end

  defp click(socket, message, button, form \\ %{}),
    do: ApprovalSidecar.click(socket, message, button, form)

  test "the Fact card approves in one click and attributes the decision to the human by convention",
       %{
         human_actor: owner
       } = context do
    port = start_listener(context)
    id = register(:fact)
    revision = get_created(:fact).payload["revision_id"]
    drain()
    assert_receive {:card, delivery, card}
    assert notice_targets(card) == %{"fact" => id, "review" => revision}
    assert card["schema"] == "2.0"
    assert card["header"]["title"]["content"] == "新事实"

    assert [{"待审正文", "sensitive body\n\nsensitive evidence"}, {"依据", "未提供"}] =
             preview_before_buttons(card)

    [confirm, reject, explore] = fact_buttons(card)
    for button <- [confirm, reject, explore], do: assert(button["delivery_id"] == delivery)

    assert %{"type" => "success", "content" => "已审批通过此修订。"} =
             click(port, message(delivery), confirm)

    assert %{"type" => "info"} = click(port, message(delivery), confirm)
    assert %{current_revision_id: ^revision, pending_revision_id: nil} = Repo.get!(Fact, id)
    assert [decision, %{action: "created"}] = Change.list(:fact, id)
    assert decision.action == "confirmed"
    assert decision.operator_id == owner.id
    assert decision.channel == "feishu_card_single_owner"
    assert decision.channel_subject == message(delivery)
    assert decision.version["revision_id"] == revision
  end

  test "a delivered correction card is stale once replaced; rejecting the replacement keeps the official version",
       %{human_actor: actor} = context do
    port = start_listener(context)
    base_statement = "退款审核通过后，款项将在 7 个工作日内原路退回。"
    statement = "退款审核通过后，款项将在 3–5 个工作日内原路退回。"
    evidence = "《退款处理说明》第 4 条，12 月修订。"
    id = register_fact(base_statement, "旧版依据，不应显示在纠错卡上。")
    base = get_created(:fact).payload["revision_id"]
    audit = %{actor_id: actor.id, channel: "http_api"}

    assert {:ok, _} =
             Facts.confirm(%{id: id, revision_id: base, expected_current_revision_id: nil}, audit)

    drain()
    refute_received {:card, _, _}
    refute_received {:patch, _, _}

    proposal = %{
      id: id,
      base_revision_id: base,
      statement: statement,
      evidence: evidence,
      request_id: "a"
    }

    assert {:ok, %{"revision_id" => a}} = LegacyKnowledgeFixture.propose(Facts, proposal, audit)
    drain()
    assert_receive {:card, old_delivery, old}
    assert notice_targets(old) == %{"fact" => id, "review" => a}
    assert old["header"]["title"]["content"] == "事实纠错"
    {snapshot, _url} = fact_footer(old)
    assert snapshot =~ "事件所指修订：#{a}"
    assert snapshot =~ "当时基准修订：#{base}"

    assert preview_before_buttons(old) == [
             {"待审正文", statement <> "\n\n" <> evidence},
             {"基准版正文", base_statement <> "\n\n旧版依据，不应显示在纠错卡上。"},
             {"依据", "未提供"}
           ]

    [confirm_a, reject_a, explore_a] = fact_buttons(old)

    assert {:ok, %{"revision_id" => b}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{proposal | statement: "Correction B", request_id: "b"},
               audit
             )

    drain()
    assert_receive {:card, delivery, newest}

    assert preview_before_buttons(newest) == [
             {"待审正文", "Correction B\n\n" <> evidence},
             {"基准版正文", base_statement <> "\n\n旧版依据，不应显示在纠错卡上。"},
             {"依据", "未提供"}
           ]

    [_, reject_b, _] = fact_buttons(newest)

    for button <- [confirm_a, reject_a, explore_a] do
      assert %{"type" => "warning", "content" => "此修订已不可操作，请查看修订状态。"} =
               click(port, message(old_delivery), button, %{"question" => "Stale?"})
    end

    assert %{current_revision_id: ^base, pending_revision_id: ^b} = Repo.get!(Fact, id)

    assert %{"type" => "success", "content" => "此修订已拒绝。"} =
             click(port, message(delivery), reject_b)

    assert %{"type" => "info", "content" => "此操作已处理，无需重复操作。"} =
             click(port, message(delivery), reject_b)

    assert %{current_revision_id: ^base, pending_revision_id: nil} = Repo.get!(Fact, id)
    assert [%{action: "rejected", version: %{"revision_id" => ^b}} | _] = Change.list(:fact, id)
    assert Repo.aggregate(Receipt, :count) == 5
    drain()
    original = message(delivery)
    assert_receive {:patch, ^original, result}
    assert_terminal(result, b, "已拒绝")
    refute_received {:patch, _, _}
    refute_received {:card, _, _}
  end

  test "long Fact text is a UTF-8 prefix marked as truncated, with a full revision link", %{
    human_actor: actor
  } do
    base_statement = "A" <> String.duplicate("甲", 500)
    statement = "B" <> String.duplicate("乙", 500)
    evidence = "E" <> String.duplicate("证", 2_000)
    id = register_fact(base_statement, nil)
    base = get_created(:fact).payload["revision_id"]
    audit = %{actor_id: actor.id, channel: "http_api"}

    assert {:ok, _} =
             Facts.confirm(%{id: id, revision_id: base, expected_current_revision_id: nil}, audit)

    assert {:ok, %{"revision_id" => revision}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{
                 id: id,
                 base_revision_id: base,
                 statement: statement,
                 evidence: evidence,
                 request_id: "long-correction"
               },
               audit
             )

    drain()
    assert_receive {:card, _, card}
    refute_received {:card, _, _}
    refute_received {:patch, _, _}

    assert preview_before_buttons(card) == [
             {"待审正文", "B" <> String.duplicate("乙", 399) <> "\n（已截断）"},
             {"基准版正文", "A" <> String.duplicate("甲", 399) <> "\n（已截断）"},
             {"依据", "未提供"}
           ]

    assert [_, _, _] = fact_buttons(card)
    assert notice_targets(card) == %{"fact" => id, "review" => revision}
  end

  for {kind, domain} <- [fact: Facts, habit: Habits] do
    @exploration_type kind
    @exploration_domain domain

    test "#{kind} form accepts distinct questions, deduplicates replays and leaves approval available",
         %{human_actor: owner} = context do
      port = start_listener(context)
      kind = @exploration_type
      domain = @exploration_domain
      event_type = "#{kind}.exploration_requested"
      assert %{type: event_type, source: "pmo"} in Routing.events()
      id = register(kind, context.current_actor)
      revision = get_created(kind).payload["revision_id"]
      drain()
      assert_receive {:card, delivery, card}
      [confirm, _, explore] = review_buttons(kind, card)
      original = message(delivery)
      assert {:ok, pending} = domain.approval(%{id: id, revision_id: revision})

      for invalid <- [%{}, %{"question" => "  "}, %{"question" => String.duplicate("证", 2731)}] do
        assert %{"type" => "error", "content" => "请填写非空调查问题（最多 8192 字节）。"} =
                 click(port, original, explore, invalid)

        refute Repo.get_by(Receipt, type: event_type)
      end

      question = "依据是什么？\n请保留原文。  "
      form = %{"question" => question}

      assert_first_question(kind, port, explore, form, {id, revision, delivery, owner.id})

      first = Repo.get_by!(Receipt, type: event_type)

      for _ <- 1..2 do
        assert %{"type" => "info", "content" => "这个问题已提交。"} =
                 click(port, original, explore, form)
      end

      second_question = String.duplicate("证", 2730) <> "??"
      assert byte_size(second_question) == 8192

      assert %{"type" => "success"} =
               click(port, original, explore, %{"question" => second_question})

      [second] = Enum.filter(Repo.all(Receipt), &(&1.type == event_type and &1.id != first.id))

      for {receipt, expected_question} <- [{first, question}, {second, second_question}] do
        assert %Receipt{
                 source: "pmo",
                 job_id: job,
                 payload:
                   %{
                     "resource_id" => ^id,
                     "revision_id" => ^revision,
                     "base_revision_id" => nil,
                     "current_revision_id" => nil,
                     "pending_revision_id" => ^revision,
                     "change" => "exploration_requested",
                     "exploration_request_id" => request,
                     "question" => ^expected_question
                   } = payload
               } = receipt

        assert {:ok, _} = Ecto.UUID.cast(request)
        assert Repo.get!(Oban.Job, job)
        refute Map.has_key?(payload, "confirmation")
        refute Map.has_key?(payload, "statement")
        refute Map.has_key?(payload, "target_actor_id")

        assert_exploration_type(kind, id, payload)
      end

      assert first.payload["exploration_request_id"] != second.payload["exploration_request_id"]
      assert Repo.aggregate(FactExploration, :count) == fact_request_count(kind)

      assert [_, _] =
               Enum.filter(Change.list(kind, id), fn change ->
                 change.action == "exploration_requested" and change.operator_id == owner.id and
                   change.channel == "feishu_card_single_owner" and
                   change.channel_subject == original
               end)

      assert {:ok, ^pending} = domain.approval(%{id: id, revision_id: revision})

      assert [{:ok, _}, {:ok, _}] =
               Enum.map([first, second], fn receipt ->
                 EventBus.lookup({"pmo", receipt.event_id})
               end)

      assert {:ok, _} =
               Routing.create(%{
                 "name" => "Exploration rule",
                 "target_ids" => [context.target_id],
                 "events" => [event_type],
                 "enabled" => true
               })

      drain()

      for _ <- 1..2 do
        assert_receive {:card, _, notice}
        refute action(notice)
        refute Jason.encode!(notice) =~ "发起探索"
      end

      refute_received {:patch, _, _}
      refute_received {:card, _, _}
      refute Repo.exists?(ApprovalDecision)

      assert %{"type" => "success"} = click(port, original, confirm)
      assert %{"type" => "info"} = click(port, original, explore, form)

      assert %{"type" => "warning"} =
               click(port, original, explore, %{"question" => "Cannot submit after approval"})

      assert Repo.aggregate(Receipt, :count) == 4
      assert %{current_revision_id: ^revision, pending_revision_id: nil} = Repo.get!(Fact, id)
    end
  end

  test "card exploration and web resource exploration reach only their own subscriptions",
       %{current_actor: agent} = context do
    socket = start_listener(context)

    types =
      ~w(fact.exploration_requested habit.exploration_requested habit.resource_exploration_requested)

    subscribe_isolated_webhooks(types)
    fact = register(:fact)
    habit = register(:habit, agent)
    drain()

    for _ <- 1..2 do
      assert_receive {:card, delivery, card}

      %{resource_type: type, resource_id: id, revision_id: revision} =
        Repo.get_by!(ApprovalCard, delivery_id: delivery)

      kind = if type == "habit", do: :habit, else: :fact
      [_, _, explore] = review_buttons(kind, card)

      assert %{"type" => "success"} =
               click(socket, message(delivery), explore, %{"question" => "Why?"})

      assert %{id: ^id, pending_revision_id: ^revision} = Repo.get!(Fact, id)
    end

    assert %{"status" => "submitted"} =
             build_conn()
             |> authenticate()
             |> post("/api/v1/habits/#{habit}/exploration-requests", %{
               request_id: "web",
               target_actor_id: agent.id,
               guidance: "Follow up off-card"
             })
             |> json_response(200)

    drain()
    expected = Enum.zip(types, [fact, habit, habit])

    for {type, resource} <- expected do
      assert_receive {:routed, ^type,
                      %{
                        "type" => ^type,
                        "source" => "pmo",
                        "payload" => %{"resource_id" => ^resource}
                      }}
    end

    refute_received {:routed, _, _}
    refute_received {:card, _, _}
    refute_received {:patch, _, _}
    refute Repo.exists?(ApprovalDecision)
    assert Repo.aggregate(FactExploration, :count) == 1
  end

  test "both pending and terminal cards project only live bindings, with a frozen revision",
       %{current_actor: agent, human_actor: owner} = context do
    socket = start_listener(context)
    author = %{actor_id: agent.id, channel: "mcp"}
    audit = %{actor_id: owner.id, channel: "http_api"}
    {f, fr} = register_revision(:fact, Facts, "Fact A", author)
    {h, hr} = register_revision(:habit, Habits, "Habit A", author)
    {other, _} = register_revision(:habit, Habits, "Unrelated A", author)

    bind(:fact, f, "项目", "甲")
    bind(:fact, f, "环境", "测试")
    bind(:habit, h, "项目", "乙")
    old_label = bind(:habit, h, "环境", "生产")
    bind(:habit, h, "环境", "预发")
    bind(:habit, other, "不相关", "不得出现")
    assert {:ok, _} = RintoPMO.PropertyFixture.label("目录", "未绑定")
    drain()

    expected = %{
      f => {fr, :fact, ["环境：测试", "项目：甲"], "Fact A"},
      h => {hr, :habit, ["环境：生产", "环境：预发", "项目：乙"], "Habit A"}
    }

    originals =
      for _ <- 1..3, into: %{} do
        assert_receive {:card, delivery, card}
        association = Repo.get_by!(ApprovalCard, delivery_id: delivery)

        if entry = expected[association.resource_id] do
          {revision, type, lines, content} = entry
          assert label_lines(card) == lines
          assert Jason.encode!(card) =~ revision
          assert Jason.encode!(card) =~ content
          if type == :habit, do: assert(Jason.encode!(card) =~ "未指定")
          {association.resource_id, {message(delivery), review_buttons(type, card)}}
        else
          assert label_lines(card) == ["不相关：不得出现"]
          {other, nil}
        end
      end

    {fact_msg, [confirm_fact, _, _]} = originals[f]
    {habit_msg, [confirm_habit, _, _]} = originals[h]
    assert {:ok, %{unbound: true}} = Labels.unbind(:habit, h, old_label)
    bind(:habit, h, "环境", "开发")
    assert %{"type" => "success"} = click(socket, habit_msg, confirm_habit)
    assert %{"type" => "success"} = click(socket, fact_msg, confirm_fact)
    assert %{pending_revision_id: nil, current_revision_id: ^hr} = Repo.get!(Fact, h)
    drain()
    assert_receive {:patch, ^fact_msg, fact_terminal}
    assert_receive {:patch, ^habit_msg, habit_terminal}
    assert label_lines(fact_terminal) == ["环境：测试", "项目：甲"]
    assert label_lines(habit_terminal) == ["环境：预发", "环境：开发", "项目：乙"]
    assert_terminal(fact_terminal, fr, "已通过")
    assert_terminal(habit_terminal, hr, "已通过")
    assert Jason.encode!(habit_terminal) =~ "Habit A"

    for {type, id, base, domain} <- [{:habit, h, hr, Habits}, {:fact, f, fr, Facts}] do
      assert {:ok, labels} = Labels.list_for(type, id)
      for label <- labels, do: assert({:ok, %{unbound: true}} = Labels.unbind(type, id, label.id))

      statement = "Rejected #{type} B"
      attrs = %{id: id, base_revision_id: base, request_id: "B", statement: statement}
      attrs = if type == :habit, do: Map.put(attrs, :applies_to, "仅支持团队"), else: attrs

      assert {:ok, %{"revision_id" => rejected}} =
               LegacyKnowledgeFixture.propose(domain, attrs, audit)

      drain()
      assert_receive {:card, delivery, pending}
      new = message(delivery)
      refute new in [habit_msg, fact_msg]
      assert label_lines(pending) == nil
      [_, reject, _] = review_buttons(type, pending)

      if type == :habit do
        assert %{"type" => "success"} = click(socket, new, reject)

        assert %{"type" => "info", "content" => "此操作已处理，无需重复操作。"} =
                 click(socket, new, reject)
      else
        assert {:ok, %{status: "rejected"}} =
                 domain.reject(%{id: id, revision_id: rejected}, audit)
      end

      assert %{pending_revision_id: nil, current_revision_id: ^base} = Repo.get!(Fact, id)
      drain()
      assert_receive {:patch, ^new, terminal}
      assert_terminal(terminal, rejected, "已拒绝")
      assert label_lines(terminal) == nil
      assert Jason.encode!(terminal) =~ statement
      refute Jason.encode!(terminal) =~ if(type == :habit, do: "Habit A", else: "Fact A")
      if type == :habit, do: assert(Jason.encode!(terminal) =~ "仅支持团队")
      refute_received {:patch, _, _}
      refute_received {:card, _, _}
    end
  end

  test "oversized label lists omit complete items rather than truncating values", %{
    current_actor: agent
  } do
    {id, _} = register_revision(:habit, Habits, "Habit A", %{actor_id: agent.id, channel: "mcp"})
    complete = String.duplicate("值", 85)
    for i <- 1..10, do: bind(:habit, id, "k#{String.pad_leading(to_string(i), 2, "0")}", complete)
    drain()
    assert_receive {:card, _, card}
    assert {lines, ["另 3 项"]} = Enum.split(label_lines(card), 7)
    assert lines == for(i <- 1..7, do: "k0#{i}：#{complete}")
  end

  test "Habit callbacks reject cross-kind and stale revisions without touching the replacement",
       %{bot: bot, human_actor: owner} = context do
    socket = start_listener(context)
    h = register(:habit, context.current_actor)
    f = register(:fact)
    first = get_created(:habit)
    drain()

    deliveries =
      for _ <- 1..2, into: %{} do
        assert_receive {:card, delivery, card}
        {Repo.get_by!(ApprovalCard, delivery_id: delivery).resource_id, {delivery, card}}
      end

    {delivery, card} = deliveries[h]
    {fact_delivery, fact} = deliveries[f]
    [confirm, reject, explore] = review_buttons(:habit, card)
    [fact_confirm, _, _] = fact_buttons(fact)
    original = message(delivery)
    association = Repo.get_by!(ApprovalCard, delivery_id: delivery)
    assert association.kind == "habit_review"

    assert {:ok, :habit_confirm, params} = KnowledgeCard.action(first)

    downgrade = %{
      "kind" => "knowledge_confirm",
      "delivery_id" => delivery,
      "operation" => "habit_confirm",
      "params" => params
    }

    for {msg, value} <- [
          {original, downgrade},
          {"wrong-message", confirm},
          {original, Map.put(confirm, "action", "archive")},
          {original, %{fact_confirm | "delivery_id" => delivery}},
          {message(fact_delivery), %{confirm | "delivery_id" => fact_delivery}}
        ] do
      assert %{"type" => "error"} = click(socket, msg, value)
    end

    assert %{type: "error"} =
             KnowledgeApproval.handle(Ecto.UUID.generate(), %{
               "message_id" => original,
               "value" => confirm
             })

    for attrs <- [
          kind: "habit_confirm",
          revision_id: get_created(:fact).payload["revision_id"],
          bot_id: Ecto.UUID.generate(),
          message_id: "forged"
        ] do
      changed = Repo.update!(Ecto.Changeset.change(association, [attrs]))

      assert %{type: "error"} =
               KnowledgeApproval.handle(bot.id, %{"message_id" => original, "value" => confirm})

      key = elem(attrs, 0)
      Repo.update!(Ecto.Changeset.change(changed, [{key, Map.fetch!(association, key)}]))
    end

    audit = %{actor_id: owner.id, channel: "http_api"}

    assert {:ok, %{content_seq: 2}} =
             LegacyKnowledgeFixture.update(
               HabitManagement,
               %{
                 id: h,
                 body: "Replacement B",
                 expected_content_seq: 1
               },
               mcp_audit(context.current_actor)
             )

    b =
      Repo.one!(
        from(r in Receipt,
          where: r.type == "habit.revision_proposed" and r.payload["change"] == "corrected"
        )
      ).payload["revision_id"]

    for action <- [confirm, reject, explore],
        do:
          assert(
            %{"type" => "warning"} = click(socket, original, action, %{"question" => "old?"})
          )

    assert %{pending_revision_id: ^b, current_revision_id: nil} = Repo.get!(Fact, h)
    assert Repo.aggregate(Receipt, :count) == 3

    drain()
    assert_receive {:card, b_delivery, b_card}
    [b_confirm, b_reject, b_explore] = review_buttons(:habit, b_card)
    assert {:ok, _} = Habits.archive(%{ids: [h]}, audit)

    for action <- [b_confirm, b_reject, b_explore],
        do:
          assert(
            %{"type" => "warning"} =
              click(socket, message(b_delivery), action, %{"question" => "archived?"})
          )

    assert Repo.aggregate(Receipt, :count) == 4
    refute Repo.exists?(ApprovalDecision)
    refute Repo.exists?(FactExploration)
  end

  test "Fact callback is scoped to a successful original delivery and ignores obsolete claims",
       context do
    socket = start_listener(context)
    id = register(:fact)
    revision = get_created(:fact).payload["revision_id"]
    drain()
    assert_receive {:card, delivery, card}
    [confirm, _, _] = fact_buttons(card)
    message_id = message(delivery)

    assert %{"type" => "error"} = click(socket, "wrong-message", confirm)

    for other <- ["not-a-uuid", Ecto.UUID.generate()] do
      assert %{"type" => "error"} =
               click(socket, message_id, %{confirm | "delivery_id" => other})
    end

    assert %{type: "error"} =
             KnowledgeApproval.handle(Ecto.UUID.generate(), %{
               "message_id" => message_id,
               "value" => confirm
             })

    attempt = Repo.get_by!(Attempt, delivery_id: delivery)

    wrong_message =
      Repo.update!(Ecto.Changeset.change(attempt, detail: %{"message_id" => "unconfirmed"}))

    assert %{"type" => "error"} = click(socket, message_id, confirm)
    Repo.update!(Ecto.Changeset.change(wrong_message, detail: attempt.detail))

    assert %{current_revision_id: nil, pending_revision_id: ^revision} = Repo.get!(Fact, id)
    assert Repo.aggregate(Receipt, :count) == 1

    # Historical card values can name arbitrary resources and carry a token
    # older than the old 24h limit; only the recorded target is ever used.
    legacy =
      Map.merge(confirm, %{
        "token" => "1." <> String.duplicate("0", 64),
        "fact_id" => Ecto.UUID.generate(),
        "revision_id" => Ecto.UUID.generate(),
        "base_revision_id" => Ecto.UUID.generate()
      })

    assert %{"type" => "success"} = click(socket, message_id, legacy)
    assert %{current_revision_id: ^revision, pending_revision_id: nil} = Repo.get!(Fact, id)
    assert Repo.aggregate(Receipt, :count) == 2
  end

  test "legacy callbacks still require an enabled, current target for the same binding",
       context do
    socket = start_listener(context)
    register(:habit, context.current_actor)
    drain()
    assert_receive {:card, delivery, card}
    target = Repo.get!(Target, context.target_id)
    button = confirmation_button(:habit, card, get_created(:habit), delivery)
    message = message(delivery)

    for invalid <- [enabled: false, current: false, binding_version: 0] do
      changed = Repo.update!(Ecto.Changeset.change(target, [invalid]))
      assert %{"type" => "error"} = click(socket, message, button)
      key = elem(invalid, 0)
      Repo.update!(Ecto.Changeset.change(changed, [{key, Map.fetch!(target, key)}]))
    end

    assert Repo.aggregate(Receipt, :count) == 1
    assert %{"type" => "success"} = click(socket, message, button)
  end

  test "Fact HTTP actions reject the removed headers without an ActorToken" do
    id = register(:fact)
    revision = get_created(:fact).payload["revision_id"]

    auth = fn ->
      valid_proof(Ecto.UUID.generate())
      |> put_req_header("x-rinto-fact-card-token", "legacy-token")
    end

    base = "/api/v1/facts/#{id}"

    for {action, params} <- [
          {"confirm", %{revision_id: revision, expected_current_revision_id: nil}},
          {"reject", %{revision_id: revision}},
          {"explorations", %{revision_id: revision, request_id: "http", question: "Why?"}}
        ] do
      assert %{"error" => "unauthorized"} =
               post(auth.(), base <> "/" <> action, params) |> json_response(401)
    end

    assert %{"error" => "unauthorized"} =
             get(auth.(), base <> "/revisions/#{revision}/approval") |> json_response(401)

    assert Repo.aggregate(Receipt, :count) == 1
  end

  test "competing card callbacks produce a single decision", context do
    port = start_listener(context)
    id = register(:fact)
    drain()
    assert_receive {:card, delivery, card}
    [confirm, reject, _] = fact_buttons(card)

    for button <- [confirm, reject],
        do: ApprovalSidecar.send_click(port, message(delivery), button)

    feedback = Enum.sort(for _ <- 1..2, do: ApprovalSidecar.read(port)["toast"]["type"])

    assert feedback == ["success", "warning"]
    assert [%{action: decision}, %{action: "created"}] = Change.list(:fact, id)
    assert decision in ["confirmed", "rejected"]
    assert Repo.aggregate(Receipt, :count) == 2
  end

  test "an explicitly older card cannot confirm newer content", context do
    socket = start_listener(context)
    id = register(:habit, context.current_actor)
    assert %{success: 2} = drain()
    assert_receive {:card, old, old_card}

    assert {:ok, %{content_seq: 2}} =
             LegacyKnowledgeFixture.update(
               HabitManagement,
               %{id: id, body: "new", expected_content_seq: 1},
               mcp_audit(context.current_actor)
             )

    path = "/api/v1/habits/#{id}/confirm"

    older = confirmation_button(:habit, old_card, get_created(:habit), old)
    assert %{"type" => "warning"} = click(socket, message(old), older)

    assert %{"type" => "error"} =
             click(socket, message(old), put_in(older, ["params", "expected_content_seq"], 2))

    assert %{success: 2} = drain()
    assert_receive {:card, current, card}
    [confirm, _, _] = review_buttons(:habit, card)

    assert %{"status" => "confirmed"} =
             post(authenticate(build_conn()), path, %{expected_content_seq: 2})
             |> json_response(200)

    assert %{"type" => "info"} = click(socket, message(current), confirm)
  end

  test "an aborted write and a disabled rule cannot produce cards", %{current_actor: agent} do
    assert {:error, :abort} =
             Repo.transact(fn ->
               assert {:ok, %{"habit_id" => _}} =
                        LegacyKnowledgeFixture.register(
                          Habits,
                          %{
                            statement: "uncommitted",
                            request_id: "habit"
                          },
                          %{actor_id: agent.id, channel: "mcp"}
                        )

               {:error, :abort}
             end)

    refute Repo.exists?(Receipt)
    refute Repo.exists?(Oban.Job)

    assert [%{id: rule}] = Routing.rules()
    assert {:ok, _} = Routing.toggle(rule, %{"enabled" => false})
    register(:habit, agent)
    receipt = get_created(:habit)
    assert %{success: 1} = drain()
    assert {:ok, %{processing: %{state: "no_match"}}} = EventBus.lookup({"pmo", receipt.event_id})
    refute Repo.exists?(Delivery)
    refute_received {:card, _, _}
  end

  defp assert_confirmation(:skill, _delivery, _receipt) do
    assert_receive {:card, _, result}
    refute action(result)
    result
  end

  defp assert_confirmation(kind, delivery, receipt) do
    original = message(delivery)
    assert_receive {:patch, ^original, result}
    assert_terminal(result, receipt.payload["revision_id"], "已通过")
    refute_received {:card, _, _}

    assert %{state: "succeeded", message_id: ^original} =
             Repo.get_by!(ApprovalCard, delivery_id: delivery)

    assert %{state: "succeeded", detail: %{"message_id" => ^original}} =
             Repo.get_by!(Attempt, delivery_id: delivery)

    if kind == :fact do
      assert %{"behaviors" => [%{"type" => "open_url", "default_url" => url}]} =
               List.last(result["body"]["elements"])

      assert URI.decode_query(URI.parse(url).query) == %{
               "fact" => receipt.payload["resource_id"],
               "review" => receipt.payload["revision_id"]
             }
    end

    result
  end

  defp subscribe_isolated_webhooks(types) do
    parent = self()

    plug = fn conn, _ ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      [target] = conn.path_info
      send(parent, {:routed, target, Jason.decode!(body)})
      Plug.Conn.send_resp(conn, 204, "")
    end

    listener =
      start_supervised!({Bandit, ip: {127, 0, 0, 1}, port: 0, startup_log: false, plug: plug})

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)

    for type <- types do
      assert {:ok, %{id: target}} =
               Targets.register(%{
                 "channel" => "webhook",
                 "name" => type,
                 "destination_url" => "http://127.0.0.1:#{port}/#{type}"
               })

      assert {:ok, _} =
               Routing.create(%{
                 "name" => type,
                 "enabled" => true,
                 "target_ids" => [target],
                 "events" => [type]
               })
    end
  end

  defp assert_first_question(:fact, port, explore, form, {id, revision, delivery, owner}) do
    # The old Fact callback reserved its first question under the unhashed key.
    original = message(delivery)

    assert {:ok, %{"exploration_request_id" => request}} =
             Facts.request_exploration(
               %{
                 id: id,
                 revision_id: revision,
                 request_id: "feishu-card:" <> delivery,
                 question: form["question"]
               },
               %{actor_id: owner, channel: "feishu_card_single_owner", channel_subject: original}
             )

    assert %Receipt{payload: %{"exploration_request_id" => ^request}} =
             Repo.get_by!(Receipt, type: "fact.exploration_requested")

    assert %{"type" => "info", "content" => "这个问题已提交。"} =
             click(port, original, explore, form)
  end

  defp assert_first_question(:habit, port, explore, form, {_id, _revision, delivery, _owner}) do
    assert %{"type" => "success", "content" => "已提交探索问题，仍可审批。"} =
             click(port, message(delivery), explore, form)
  end

  defp assert_exploration_type(:fact, id, payload), do: assert(%{"fact_id" => ^id} = payload)

  defp assert_exploration_type(:habit, id, payload) do
    assert %{"habit_id" => ^id, "content_seq" => 1, "exploration_request_id" => request} = payload
    refute Map.has_key?(payload, "fact_id")

    assert {:error, :not_found} =
             LegacyKnowledgeFixture.complete_exploration(
               Facts,
               %{exploration_request_id: request, evidence: "x"},
               %{channel: "adapter"}
             )
  end

  defp fact_request_count(:fact), do: 2
  defp fact_request_count(:habit), do: 0

  defp assert_terminal_preview(:skill, result),
    do: refute(Jason.encode!(result) =~ "sensitive body")

  defp assert_terminal_preview(_kind, result),
    do: assert(Jason.encode!(result) =~ "sensitive body")

  defp assert_terminal(result, revision, label) do
    wire = Jason.encode!(result)
    assert wire =~ label
    assert wire =~ revision

    refute String.contains?(wire, [
             "确认此版本",
             "callback",
             "fact_exploration",
             "knowledge_confirm",
             "待审批"
           ])
  end

  defp assert_next_approval(:skill, _id, _receipt, _delivery, _button, _socket, _actor), do: :ok

  defp assert_next_approval(kind, id, receipt, a_delivery, a_button, socket, actor) do
    a = receipt.payload["revision_id"]
    context = if kind == :fact, do: Facts, else: Habits
    audit = %{actor_id: actor.id, channel: "http"}

    assert {:ok, %{"revision_id" => b}} =
             LegacyKnowledgeFixture.propose(
               context,
               %{id: id, base_revision_id: a, statement: "Version B", request_id: "b"},
               audit
             )

    drain()
    assert_receive {:card, b_delivery, b_card}
    assert b_delivery != a_delivery
    assert b_card["config"]["update_multi"] == true

    assert %{type: feedback} =
             KnowledgeApproval.handle(
               Repo.get_by!(ApprovalCard, delivery_id: b_delivery).bot_id,
               %{
                 "message_id" => message(b_delivery),
                 "value" => a_button
               }
             )

    assert feedback == "error"
    assert %{"type" => status} = click(socket, message(a_delivery), a_button)
    assert status in ["info", "warning"]

    assert {:ok, %{status: "already_confirmed"}} =
             context.confirm(%{id: id, revision_id: a, expected_current_revision_id: nil}, audit)

    assert {:ok, %{reviewable: true}} = context.approval(%{id: id, revision_id: b})
    assert %{success: 0} = drain()
    refute_received {:card, _, _}
    refute_received {:patch, _, _}
  end

  defp label_lines(%{"body" => %{"elements" => elements}}) do
    elements
    |> Enum.drop_while(&(get_in(&1, ["text", "content"]) != "标签"))
    |> case do
      [_, %{"text" => %{"tag" => "plain_text", "content" => labels}} | _] ->
        String.split(labels, "\n")

      [] ->
        nil
    end
  end

  defp bind(type, id, name, value) do
    {:ok, %{id: label}} = RintoPMO.PropertyFixture.label(name, value)
    assert {:ok, %{id: ^label}} = Labels.bind(type, id, {:id, label})
    label
  end

  defp register_revision(type, domain, statement, audit) do
    input = %{statement: statement, request_id: statement}
    input = if type == :fact, do: Map.put(input, :subject, "Topic"), else: input
    assert {:ok, result} = LegacyKnowledgeFixture.register(domain, input, audit)
    {result["#{type}_id"], result["pending_revision_id"]}
  end

  defp register(:habit, actor) do
    assert {:ok, %{"habit_id" => id}} =
             LegacyKnowledgeFixture.register(
               HabitManagement,
               %{body: "sensitive body", request_id: "habit", reference: nil, source: nil},
               mcp_audit(actor)
             )

    id
  end

  defp register(:skill, actor) do
    assert {:ok, %{"skill_id" => id}} =
             Skills.submit(
               %{
                 name: "name",
                 body: "sensitive body",
                 sources: [],
                 request_id: "skill"
               },
               mcp_audit(actor)
             )

    id
  end

  defp register(:fact, _actor), do: register(:fact)

  defp mcp_audit(actor), do: %{actor_id: actor.id, channel: "mcp"}

  defp register(:fact), do: register_fact("sensitive body", "sensitive evidence")

  defp register_fact(statement, evidence) do
    assert {:ok, %{"fact_id" => id}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{
                 subject: "Annotation",
                 statement: statement,
                 evidence: evidence,
                 request_id: "fact"
               },
               legacy_audit()
             )

    id
  end

  defp fake_feishu(
         %{request_path: "/open-apis/auth/v3/tenant_access_token/internal"} = conn,
         _parent
       ),
       do: Req.Test.json(conn, %{code: 0, tenant_access_token: "tenant-token", expire: 7_200})

  defp fake_feishu(%{request_path: "/open-apis/im/v1/messages"} = conn, parent) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    params = Jason.decode!(body)
    delivery = params["uuid"]
    assert params["msg_type"] == "interactive"
    send(parent, {:card, delivery, Jason.decode!(params["content"])})
    Req.Test.json(conn, %{code: 0, data: %{message_id: message(delivery)}})
  end

  defp fake_feishu(
         %{method: "PATCH", path_info: ["open-apis", "im", "v1", "messages", id]} = conn,
         parent
       ) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    %{"content" => content} = Jason.decode!(body)
    send(parent, {:patch, id, Jason.decode!(content)})
    Req.Test.json(conn, %{code: 0})
  end

  defp drain, do: Oban.drain_queue(queue: :default, with_recursion: true)
  defp get_created(:skill), do: Repo.get_by!(Receipt, type: "skill.created")

  defp get_created(kind) do
    Repo.one!(
      from(r in Receipt,
        where: r.type == ^"#{kind}.revision_proposed" and r.payload["change"] == "created"
      )
    )
  end

  defp action(card) do
    Enum.find_value(card["elements"] || [], fn element ->
      get_in(element, ["actions", Access.at(0), "value"])
    end)
  end

  defp assert_no_evidence_leak(:fact, _result), do: :ok

  defp assert_no_evidence_leak(_kind, result),
    do: refute(Jason.encode!(result) =~ "sensitive evidence")

  defp assert_candidate_preview(:fact, card) do
    assert [{"待审正文", "sensitive body\n\nsensitive evidence"}, {"依据", "未提供"}] =
             preview_before_buttons(card)
  end

  defp assert_candidate_preview(:habit, card) do
    assert Jason.encode!(card) =~ "未指定"
    assert Jason.encode!(card) =~ "sensitive body"
  end

  defp assert_candidate_preview(:skill, card) do
    refute String.contains?(Jason.encode!(card), ["sensitive body", "sensitive evidence"])
  end

  defp preview_before_buttons(%{"body" => %{"elements" => elements}}) do
    elements
    |> Enum.take_while(&(&1["tag"] == "div"))
    |> Enum.map(fn %{"text" => %{"tag" => "plain_text", "content" => content}} -> content end)
    |> Enum.chunk_every(2)
    |> Enum.map(fn [label, content] -> {label, content} end)
  end

  defp fact_buttons(card), do: review_buttons(:fact, card)

  defp review_buttons(type, %{"header" => header, "body" => %{"elements" => elements}}) do
    assert [%{"text" => %{"content" => "待审批"}}] = header["text_tag_list"]

    {[_ | _], controls} = Enum.split_while(elements, &(&1["tag"] == "div"))

    {decisions, form} =
      case {type, controls} do
        {:fact, [%{"tag" => "hr"}, decisions, form, %{"tag" => "hr"}, _footer]} ->
          {decisions, form}

        {:habit, [decisions, form]} ->
          {decisions, form}
      end

    assert %{
             "tag" => "column_set",
             "columns" => [%{"elements" => [confirm]}, %{"elements" => [reject]}]
           } = decisions

    assert %{"type" => "primary_filled", "text" => %{"content" => "审批通过"}} = confirm
    assert %{"type" => "default", "text" => %{"content" => "审批拒绝"}} = reject
    name = "#{type}_exploration"
    assert %{"tag" => "form", "name" => ^name, "elements" => [panel]} = form

    assert %{
             "tag" => "collapsible_panel",
             "expanded" => false,
             "header" => %{"title" => %{"content" => "探索 · 提出问题，不影响审批"}},
             "elements" => [input, explore]
           } = panel

    assert %{"tag" => "input", "name" => "question", "required" => true} = input
    assert %{"form_action_type" => "submit", "text" => %{"content" => "发起探索"}} = explore

    for {button, action} <- Enum.zip([confirm, reject, explore], ~w(confirm reject explorations)) do
      assert %{
               "behaviors" => [%{"type" => "callback", "value" => %{"action" => ^action} = value}]
             } = button

      refute Map.has_key?(button, "url")
      assert Map.keys(value) |> Enum.sort() == ~w(action delivery_id kind)
      assert value["kind"] == "#{type}_card_action"
      value
    end
  end

  defp fact_footer(%{"body" => %{"elements" => elements}}) do
    assert %{
             "tag" => "column_set",
             "columns" => [%{"elements" => [record]}, %{"elements" => [link]}]
           } = List.last(elements)

    assert %{
             "tag" => "collapsible_panel",
             "expanded" => false,
             "header" => %{"title" => %{"content" => "版本记录"}},
             "elements" => [_, %{"text" => %{"content" => snapshot}}]
           } = record

    assert %{
             "text" => %{"content" => "查看修订状态"},
             "behaviors" => [%{"type" => "open_url", "default_url" => url}]
           } = link

    {snapshot, url}
  end

  defp notice_targets(card) do
    url =
      case card do
        %{"body" => _body} ->
          {_snapshot, url} = fact_footer(card)
          url

        %{"elements" => elements} ->
          Enum.find_value(elements, &get_in(&1, ["actions", Access.at(0), "url"]))
      end

    assert %URI{
             scheme: "https",
             host: "pmo.example.test",
             port: 8443,
             path: "/facts",
             query: query
           } =
             URI.parse(url)

    URI.decode_query(query)
  end

  # Simulate the exact payload of a Fact button delivered before RINTO-154.
  defp confirmation_button(:fact, card, receipt, delivery) do
    assert [_, _, _] = fact_buttons(card)
    assert {:ok, :fact_confirm, params} = KnowledgeCard.action(receipt)
    assert notice_targets(card) == %{"fact" => params["id"], "review" => params["revision_id"]}

    %{
      "kind" => "knowledge_confirm",
      "operation" => "fact_confirm",
      "delivery_id" => delivery,
      "params" => params
    }
  end

  defp confirmation_button(:habit, card, receipt, delivery) do
    assert [_, _, _] = review_buttons(:habit, card)
    association = Repo.get_by!(ApprovalCard, delivery_id: delivery)
    Repo.update!(Ecto.Changeset.change(association, kind: "habit_confirm"))
    assert {:ok, historic} = KnowledgeCard.render(receipt, delivery)
    historic |> Jason.encode!() |> Jason.decode!() |> action()
  end

  defp confirmation_button(:skill, card, _receipt, _delivery), do: action(card)

  defp message(delivery), do: "msg-" <> delivery
  defp timestamp, do: System.system_time(:second) |> Integer.to_string()

  defp valid_proof(delivery, message_id \\ nil) do
    timestamp = timestamp()
    message_id = message_id || message(delivery)
    key = :crypto.mac(:hmac, :sha256, @secret, "pmo:feishu:knowledge-approval:v1")
    mac = :crypto.mac(:hmac, :sha256, key, Jason.encode!([delivery, message_id, timestamp]))
    proof(delivery, message_id, timestamp, Base.encode16(mac, case: :lower))
  end

  defp proof(delivery, message, timestamp, mac) do
    build_conn()
    |> put_req_header("x-rinto-approval-delivery", delivery)
    |> put_req_header("x-rinto-approval-message", message)
    |> put_req_header("x-rinto-approval-timestamp", timestamp)
    |> put_req_header("x-rinto-approval-signature", mac)
  end
end
