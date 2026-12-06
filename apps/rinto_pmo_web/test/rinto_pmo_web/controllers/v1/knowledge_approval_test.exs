defmodule RintoPMOWeb.V1.KnowledgeApprovalTest do
  use RintoPMOWeb.MCPHelpers, async: false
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

  alias RintoPMO.Knowledge.{Change, Fact, Facts, Habits}
  alias RintoPMO.Notify.Bot
  alias RintoPMOWeb.MCP.FixtureServer, as: All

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
    events = ~w(habit.created habit.updated fact.created fact.updated skill.created skill.updated)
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
      id = register(kind)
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
      refute Jason.encode!(result) =~ "sensitive body"
      refute Jason.encode!(result) =~ "sensitive evidence"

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
    assert {:ok, %{"revision_id" => b}} = Facts.propose(proposal, audit)

    assert {:ok, %{"revision_id" => latest}} =
             Facts.propose(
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

  test "clicking a delivered skill card after an edit does not approve its replacement",
       context do
    port = start_listener(context)
    id = register(:skill)
    drain()
    assert_receive {:card, delivery, card}

    assert {:ok, %{content_seq: 2, approved: false}} =
             call(All, "skill_update", %{
               "id" => id,
               "name" => "name",
               "body" => "v2",
               "sources" => [],
               "expected_content_seq" => 1
             })

    assert %{"type" => "warning", "content" => "此版本无法确认，请刷新知识库后重新核对。"} =
             click(port, message(delivery), action(card))

    assert %{"detail" => %{"approved" => false, "content_seq" => 2}} =
             get(authenticate(build_conn()), "/api/v1/knowledge-library?tab=skill&id=#{id}")
             |> json_response(200)

    assert Repo.aggregate(Receipt, :count) == 2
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

    assert [{"待审正文", "sensitive body"}, {"依据", "sensitive evidence"}] =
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

    assert {:ok, %{"revision_id" => a}} = Facts.propose(proposal, audit)
    drain()
    assert_receive {:card, old_delivery, old}
    assert notice_targets(old) == %{"fact" => id, "review" => a}
    assert old["header"]["title"]["content"] == "事实纠错"
    {snapshot, _url} = fact_footer(old)
    assert snapshot =~ "事件所指修订：#{a}"
    assert snapshot =~ "当时基准修订：#{base}"

    assert preview_before_buttons(old) == [
             {"待审正文", statement},
             {"基准版正文", base_statement},
             {"依据", evidence}
           ]

    [confirm_a, reject_a, explore_a] = fact_buttons(old)

    assert {:ok, %{"revision_id" => b}} =
             Facts.propose(%{proposal | statement: "Correction B", request_id: "b"}, audit)

    drain()
    assert_receive {:card, delivery, newest}

    assert preview_before_buttons(newest) == [
             {"待审正文", "Correction B"},
             {"基准版正文", base_statement},
             {"依据", evidence}
           ]

    [_, reject_b, _] = fact_buttons(newest)

    for button <- [confirm_a, reject_a, explore_a] do
      assert %{"type" => "warning", "content" => "此修订已不可操作，请查看修订状态。"} =
               click(port, message(old_delivery), button, %{"question" => "Stale?"})
    end

    assert %{current_revision_id: ^base, pending_revision_id: ^b} = Repo.get!(Fact, id)

    assert %{"type" => "success", "content" => "此修订已拒绝。"} =
             click(port, message(delivery), reject_b)

    assert %{"type" => "success"} = click(port, message(delivery), reject_b)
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
             Facts.propose(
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
             {"依据", "E" <> String.duplicate("证", 399) <> "\n（已截断）"}
           ]

    assert [_, _, _] = fact_buttons(card)
    assert notice_targets(card) == %{"fact" => id, "review" => revision}
  end

  test "exploration submits the isolated form once and does not gate approval", context do
    port = start_listener(context)
    id = register(:fact)
    revision = get_created(:fact).payload["revision_id"]
    drain()
    assert_receive {:card, delivery, card}
    [confirm, _, explore] = fact_buttons(card)
    message = message(delivery)

    for question <- ["  ", String.duplicate("证", 2731), nil] do
      assert %{"type" => "error", "content" => "请填写非空调查问题（最多 8192 字节）。"} =
               click(port, message, explore, %{"question" => question})

      refute Repo.get_by(Receipt, type: "fact.exploration_requested")
    end

    question = String.duplicate("证", 2730) <> "??"
    assert byte_size(question) == 8192
    form = %{"question" => question}

    for _ <- 1..2 do
      assert %{"type" => "success", "content" => "已发起探索；仍可继续审批。"} =
               click(port, message, explore, form)
    end

    assert %{"type" => "warning", "content" => "此卡已发起探索，请查看修订状态。"} =
             click(port, message, explore, %{"question" => "Another question?"})

    assert %Receipt{
             job_id: job,
             payload: %{
               "resource_id" => ^id,
               "revision_id" => ^revision,
               "exploration_request_id" => request,
               "question" => ^question
             }
           } = Repo.get_by!(Receipt, type: "fact.exploration_requested")

    assert {:ok, _} = Ecto.UUID.cast(request)
    assert Repo.get!(Oban.Job, job)

    assert {:ok, _rule} =
             Routing.create(%{
               "name" => "Exploration rule",
               "target_ids" => [context.target_id],
               "events" => ["fact.exploration_requested"],
               "enabled" => true
             })

    drain()
    assert_receive {:card, _, notice}
    refute action(notice)
    refute_received {:patch, _, _}
    assert %{current_revision_id: nil, pending_revision_id: ^revision} = Repo.get!(Fact, id)
    assert %{"type" => "success"} = click(port, message, confirm)
    assert %{"type" => "success"} = click(port, message, explore, form)
    assert Repo.aggregate(Receipt, :count) == 3
    assert %{current_revision_id: ^revision, pending_revision_id: nil} = Repo.get!(Fact, id)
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
    register(:habit)
    drain()
    assert_receive {:card, delivery, card}
    target = Repo.get!(Target, context.target_id)
    button = action(card)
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
    id = register(:habit)
    assert %{success: 2} = drain()
    assert_receive {:card, old, old_card}

    assert {:ok, %{content_seq: 2}} =
             call(All, "habit_update", %{"id" => id, "body" => "new", "expected_content_seq" => 1})

    path = "/api/v1/habits/#{id}/confirm"

    older = action(old_card)
    assert %{"type" => "warning"} = click(socket, message(old), older)

    assert %{"type" => "error"} =
             click(socket, message(old), put_in(older, ["params", "expected_content_seq"], 2))

    assert %{success: 2} = drain()
    assert_receive {:card, current, card}
    assert action(card)["params"]["expected_content_seq"] == 2

    assert %{"status" => "confirmed"} =
             post(authenticate(build_conn()), path, %{expected_content_seq: 2})
             |> json_response(200)

    assert %{"type" => "info"} = click(socket, message(current), action(card))
  end

  test "an aborted write and a disabled rule cannot produce cards", %{current_actor: agent} do
    assert {:error, :abort} =
             Repo.transact(fn ->
               assert {:ok, %{"habit_id" => _}} =
                        Habits.register(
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
    register(:habit)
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
      assert [_, %{"behaviors" => [%{"type" => "open_url", "default_url" => url}]}] =
               result["body"]["elements"]

      assert URI.decode_query(URI.parse(url).query) == %{
               "fact" => receipt.payload["resource_id"],
               "review" => receipt.payload["revision_id"]
             }
    end

    result
  end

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
             context.propose(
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

  defp register(:habit) do
    assert {:ok, %{"habit_id" => id}} =
             call(All, "habit_register", %{"body" => "sensitive body", "request_id" => "habit"})

    id
  end

  defp register(:skill) do
    assert {:ok, %{"skill_id" => id}} =
             call(All, "skill_submit", %{
               "name" => "name",
               "body" => "sensitive body",
               "sources" => [],
               "request_id" => "skill"
             })

    id
  end

  defp register(:fact), do: register_fact("sensitive body", "sensitive evidence")

  defp register_fact(statement, evidence) do
    assert {:ok, %{"fact_id" => id}} =
             call(All, "fact_register", %{
               "subject" => "Annotation",
               "statement" => statement,
               "evidence" => evidence,
               "request_id" => "fact"
             })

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
  defp get_created(kind), do: Repo.get_by!(Receipt, type: "#{kind}.created")

  defp action(card) do
    Enum.find_value(card["elements"], fn element ->
      get_in(element, ["actions", Access.at(0), "value"])
    end)
  end

  defp assert_candidate_preview(:fact, card) do
    assert [{"待审正文", "sensitive body"}, {"依据", "sensitive evidence"}] =
             preview_before_buttons(card)
  end

  defp assert_candidate_preview(_kind, card) do
    refute String.contains?(Jason.encode!(card), ["sensitive body", "sensitive evidence"])
  end

  defp preview_before_buttons(%{"body" => %{"elements" => elements}}) do
    elements
    |> Enum.take_while(&(&1["tag"] == "div"))
    |> Enum.map(fn %{"text" => %{"tag" => "plain_text", "content" => content}} -> content end)
    |> Enum.chunk_every(2)
    |> Enum.map(fn [label, content] -> {label, content} end)
  end

  defp fact_buttons(%{"header" => header, "body" => %{"elements" => elements}}) do
    assert [%{"text" => %{"content" => "待审批"}}] = header["text_tag_list"]

    assert {[%{}, %{"text" => %{"text_size" => "heading-2"}} | _],
            [%{"tag" => "hr"}, decisions, form, %{"tag" => "hr"}, _footer]} =
             Enum.split_while(elements, &(&1["tag"] == "div"))

    assert %{
             "tag" => "column_set",
             "columns" => [%{"elements" => [confirm]}, %{"elements" => [reject]}]
           } = decisions

    assert %{"type" => "primary_filled", "text" => %{"content" => "审批通过"}} = confirm
    assert %{"type" => "default", "text" => %{"content" => "审批拒绝"}} = reject
    assert %{"tag" => "form", "name" => "fact_exploration", "elements" => [panel]} = form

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
      assert value["kind"] == "fact_card_action"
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

  defp confirmation_button(_kind, card, _receipt, _delivery), do: action(card)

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
