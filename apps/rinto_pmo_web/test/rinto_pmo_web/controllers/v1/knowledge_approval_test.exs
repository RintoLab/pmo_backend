defmodule RintoPMOWeb.V1.KnowledgeApprovalTest do
  use RintoPMOWeb.MCPHelpers, async: false
  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.{EventBus, Notify, Repo}
  alias RintoPMO.EventBus.{Delivery, FactCardAction, KnowledgeCard, Receipt, Routing, Targets}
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

    Application.put_env(:rinto_pmo, Notify, req_options: [plug: {Req.Test, __MODULE__}])
    Req.Test.set_req_test_to_shared()
    parent = self()
    Req.Test.stub(__MODULE__, &fake_feishu(&1, parent))

    bot =
      Repo.insert!(%Bot{
        name: "Fake knowledge bot",
        app_id: "test-knowledge",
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

    %{bot: bot}
  end

  for type <- [:habit, :fact, :skill] do
    @type_under_test type
    test "#{type}: real bus delivery and exact, receipt-backed confirmation",
         %{bot: bot} do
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
      timestamp = timestamp()
      conn = proof(delivery, message(delivery), timestamp, String.duplicate("0", 64))
      assert %{"error" => "unauthorized"} = post(conn, path, body) |> json_response(401)

      assert %{"error" => "unauthorized"} =
               post(valid_proof(delivery, "wrong-message"), path, body) |> json_response(401)

      wrong_path = "/api/v1/#{kind}s/#{UUIDv7.generate()}/confirm"

      assert %{"error" => "unauthorized"} =
               post(valid_proof(delivery), wrong_path, body) |> json_response(401)

      assert Repo.aggregate(Receipt, :count) == 1

      assert %{"status" => "confirmed"} =
               post(valid_proof(delivery), path, body) |> json_response(200)

      assert %{"status" => "already_confirmed"} =
               post(valid_proof(delivery), path, body) |> json_response(200)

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
      assert_receive {:card, _confirmation_delivery, result}
      assert is_list(result["elements"])
      refute action(result)
      refute Jason.encode!(result) =~ "sensitive body"
      refute Jason.encode!(result) =~ "sensitive evidence"

      for card <- [candidate, result] do
        refute String.contains?(Jason.encode!(card), [@secret, "tenant-token"])
      end

      assert_candidate_preview(kind, candidate)

      refute String.contains?(Jason.encode!(receipt.payload), [
               "sensitive body",
               "sensitive evidence"
             ])
    end

    test "#{type}: Node click adapter confirms only the recorded version (legacy callback for Fact)" do
      port = start_loopback_endpoint()
      kind = @type_under_test
      register(kind)
      drain()
      assert_receive {:card, delivery, card}
      button = confirmation_button(kind, card, get_created(kind), delivery)
      assert %{"type" => "error"} = click(port, "other-message", button)
      assert %{"type" => "success"} = click(port, message(delivery), button)
      assert %{"type" => "info"} = click(port, message(delivery), button)
      assert Repo.aggregate(Receipt, :count) == 2
    end
  end

  test "a delayed Fact card points to the old target and the protected read reports the live pointers",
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
    assert_receive {:card, _, _initial}
    assert_receive {:card, _, _confirmed}
    assert_receive {:card, old_delivery, old}
    assert_receive {:card, _, newest}

    assert notice_targets(newest) == %{"fact" => id, "review" => latest}
    assert notice_targets(old) == %{"fact" => id, "review" => b}
    wire = Jason.encode!(old)
    assert wire =~ "事件所指修订：#{b}"
    assert wire =~ "当时正式版：#{a}"
    assert wire =~ "当时应审版：#{b}"
    assert wire =~ "当时基准修订：#{a}"
    refute wire =~ latest
    refute wire =~ "First correction"
    assert is_list(old["elements"])
    refute action(old)

    %{"fact" => fact, "review" => target} = notice_targets(old)
    approval = "/api/v1/facts/#{fact}/revisions/#{target}/approval"
    assert %{"error" => "unauthorized"} = get(build_conn(), approval) |> json_response(401)

    assert %{
             "classification" => "superseded",
             "current_revision_id" => ^a,
             "pending_revision_id" => ^latest,
             "reviewable" => false
           } = get(authenticate(build_conn()), approval) |> json_response(200)

    assert %{"error" => "fact_revision_conflict"} =
             post(valid_proof(old_delivery), "/api/v1/facts/#{id}/confirm", %{
               revision_id: b,
               expected_current_revision_id: a
             })
             |> json_response(409)
  end

  test "clicking a delivered skill card after an edit does not approve its replacement" do
    port = start_loopback_endpoint()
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

  defp start_loopback_endpoint do
    listener =
      start_supervised!({Bandit, plug: RintoPMOWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    port
  end

  defp click(port, message_id, button, form \\ %{}) do
    script = Path.expand("../../../../../../test_support/knowledge_card_click.cjs", __DIR__)
    args = [script, to_string(port), message_id, Jason.encode!(button), Jason.encode!(form)]
    {result, 0} = System.cmd("node", args)
    Jason.decode!(result)["toast"]
  end

  test "the Fact card approves in one click and attributes the decision to the human by convention",
       %{
         human_actor: owner
       } do
    port = start_loopback_endpoint()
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
    assert Enum.map([confirm, reject, explore], & &1["token"]) |> Enum.uniq() |> length() == 3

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
       %{human_actor: actor} do
    port = start_loopback_endpoint()
    base_statement = "退款审核通过后，款项将在 7 个工作日内原路退回。"
    statement = "退款审核通过后，款项将在 3–5 个工作日内原路退回。"
    evidence = "《退款处理说明》第 4 条，12 月修订。"
    id = register_fact(base_statement, "旧版依据，不应显示在纠错卡上。")
    base = get_created(:fact).payload["revision_id"]
    audit = %{actor_id: actor.id, channel: "http_api"}

    assert {:ok, _} =
             Facts.confirm(%{id: id, revision_id: base, expected_current_revision_id: nil}, audit)

    drain()
    assert_receive {:card, _, initial}
    assert_receive {:card, _, confirmed}

    for notice <- [initial, confirmed] do
      assert is_list(notice["elements"])
      refute action(notice)
      refute Jason.encode!(notice) =~ base_statement
    end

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
      assert button["revision_id"] == a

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
    assert_receive {:card, _, _initial}
    assert_receive {:card, _, _confirmed}
    assert_receive {:card, _, card}

    assert preview_before_buttons(card) == [
             {"待审正文", "B" <> String.duplicate("乙", 399) <> "\n（已截断）"},
             {"基准版正文", "A" <> String.duplicate("甲", 399) <> "\n（已截断）"},
             {"依据", "E" <> String.duplicate("证", 399) <> "\n（已截断）"}
           ]

    assert [_, _, _] = fact_buttons(card)
    assert notice_targets(card) == %{"fact" => id, "review" => revision}
  end

  test "exploration submits the isolated form once and does not gate approval" do
    port = start_loopback_endpoint()
    id = register(:fact)
    revision = get_created(:fact).payload["revision_id"]
    drain()
    assert_receive {:card, delivery, card}
    [confirm, _, explore] = fact_buttons(card)
    message = message(delivery)

    assert %{"type" => "error", "content" => "请填写非空调查问题（最多 8192 字节）。"} =
             click(port, message, explore, %{"question" => "  "})

    refute Repo.get_by(Receipt, type: "fact.exploration_requested")

    form = %{"question" => "What supports this claim?"}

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
               "question" => "What supports this claim?"
             }
           } = Repo.get_by!(Receipt, type: "fact.exploration_requested")

    assert {:ok, _} = Ecto.UUID.cast(request)
    assert Repo.get!(Oban.Job, job)
    assert %{current_revision_id: nil, pending_revision_id: ^revision} = Repo.get!(Fact, id)
    assert %{"type" => "success"} = click(port, message, confirm)
    assert %{"type" => "success"} = click(port, message, explore, form)
    assert Repo.aggregate(Receipt, :count) == 3
    assert %{current_revision_id: ^revision, pending_revision_id: nil} = Repo.get!(Fact, id)
  end

  test "Fact action tokens fail closed for other scopes, untrusted callbacks, and expiration" do
    port = start_loopback_endpoint()
    id = register(:fact)
    receipt = get_created(:fact)
    revision = receipt.payload["revision_id"]
    drain()
    assert_receive {:card, delivery, card}
    [confirm, _, _] = fact_buttons(card)
    token = confirm["token"]
    path = "/api/v1/facts/#{id}/confirm"
    body = %{"revision_id" => revision, "expected_current_revision_id" => nil}

    for {request_path, params} <- [
          {"/api/v1/facts/#{id}/reject", Map.delete(body, "expected_current_revision_id")},
          {"/api/v1/facts/#{Ecto.UUID.generate()}/confirm", body},
          {path, %{body | "revision_id" => Ecto.UUID.generate()}},
          {path, %{body | "expected_current_revision_id" => Ecto.UUID.generate()}}
        ] do
      assert %{"error" => "unauthorized"} =
               post(fact_proof(delivery, token), request_path, params) |> json_response(401)
    end

    assert %{"error" => "unauthorized"} =
             get(fact_proof(delivery, token), path) |> json_response(401)

    assert %{"error" => "unauthorized"} =
             post(put_req_header(build_conn(), "x-rinto-fact-card-token", token), path, body)
             |> json_response(401)

    assert %{"error" => "unauthorized"} =
             post(
               valid_proof(delivery),
               "/api/v1/facts/#{id}/reject",
               Map.take(body, ["revision_id"])
             )
             |> json_response(401)

    assert %{"type" => "error"} = click(port, "wrong-message", confirm)

    assert %{"type" => "error"} =
             click(port, message(delivery), %{confirm | "delivery_id" => Ecto.UUID.generate()})

    {:ok, target} = FactCardAction.candidate(receipt)
    now = System.system_time(:second)
    expired = FactCardAction.issue(@secret, delivery, "confirm", target, now - 86_400)

    assert {:ok, :fact_confirm, _} =
             FactCardAction.authorize(@secret, delivery, path, target, expired, now - 1)

    assert %{"type" => "warning", "content" => "卡片授权已过期，请查看修订状态。"} =
             click(port, message(delivery), %{confirm | "token" => expired})

    assert %{current_revision_id: nil, pending_revision_id: ^revision} = Repo.get!(Fact, id)
    assert Repo.aggregate(Receipt, :count) == 1

    conn = post(fact_proof(delivery, token), path, body)
    assert %{"status" => "confirmed"} = json_response(conn, 200)
    refute inspect(conn) =~ token
  end

  test "competing card callbacks produce a single decision" do
    port = start_loopback_endpoint()
    id = register(:fact)
    drain()
    assert_receive {:card, delivery, card}
    [confirm, reject, _] = fact_buttons(card)

    feedback =
      [confirm, reject]
      |> Task.async_stream(&click(port, message(delivery), &1))
      |> Enum.map(fn {:ok, toast} -> toast["type"] end)
      |> Enum.sort()

    assert feedback == ["success", "warning"]
    assert [%{action: decision}, %{action: "created"}] = Change.list(:fact, id)
    assert decision in ["confirmed", "rejected"]
    assert Repo.aggregate(Receipt, :count) == 2
  end

  test "an explicitly older card cannot confirm newer content" do
    id = register(:habit)
    assert %{success: 2} = drain()
    assert_receive {:card, old, _}

    assert {:ok, %{content_seq: 2}} =
             call(All, "habit_update", %{"id" => id, "body" => "new", "expected_content_seq" => 1})

    path = "/api/v1/habits/#{id}/confirm"

    assert %{"error" => "knowledge_content_conflict"} =
             post(valid_proof(old), path, %{expected_content_seq: 1}) |> json_response(409)

    assert %{"error" => "unauthorized"} =
             post(valid_proof(old), path, %{expected_content_seq: 2}) |> json_response(401)

    assert %{success: 2} = drain()
    assert_receive {:card, current, card}
    assert action(card)["params"]["expected_content_seq"] == 2

    assert %{"status" => "confirmed"} =
             post(authenticate(build_conn()), path, %{expected_content_seq: 2})
             |> json_response(200)

    assert %{"status" => "already_confirmed"} =
             post(valid_proof(current), path, %{expected_content_seq: 2}) |> json_response(200)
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

  defp fact_buttons(%{"header" => header, "body" => %{"elements" => elements}} = card) do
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
      refute inspect(notice_targets(card)) =~ value["token"]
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

  defp fact_proof(delivery, token) do
    timestamp = timestamp()
    message = message(delivery)
    key = :crypto.mac(:hmac, :sha256, @secret, "pmo:feishu:fact-card-callback:v1")
    mac = :crypto.mac(:hmac, :sha256, key, Jason.encode!([delivery, message, timestamp, token]))

    proof(delivery, message, timestamp, Base.encode16(mac, case: :lower))
    |> put_req_header("x-rinto-fact-card-token", token)
  end

  defp proof(delivery, message, timestamp, mac) do
    build_conn()
    |> put_req_header("x-rinto-approval-delivery", delivery)
    |> put_req_header("x-rinto-approval-message", message)
    |> put_req_header("x-rinto-approval-timestamp", timestamp)
    |> put_req_header("x-rinto-approval-signature", mac)
  end
end
