defmodule RintoPMOWeb.NotificationBusTest do
  use RintoPMOWeb.ConnCase, async: false

  alias RintoPMO.{Documents, Notify, Repo}
  alias RintoPMO.EventBus.Delivery
  alias RintoPMO.Notify.{Bot, Vault}

  @base "/api/v1/notifications"
  @type_name "conversation.stage_completed"

  setup do
    server =
      start_supervised!(
        {Bandit, ip: {127, 0, 0, 1}, port: 0, startup_log: false, plug: RintoPMOWeb.Endpoint}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{ingress: "http://127.0.0.1:#{port}/webhook"}
  end

  test "HTTP body alone declares the source, type and business context", %{ingress: url} do
    original = event("issue")
    payload = original["payload"]

    for bad <- [
          Map.delete(original, "source"),
          %{original | "source" => "  "},
          Map.put(original, "type", "document.created"),
          Map.put(original, "target_id", "bot"),
          %{original | "payload" => Map.put(payload, "url", "https://example.test")},
          %{original | "payload" => Map.delete(payload, "agent_id")},
          %{original | "payload" => Map.delete(payload, "context")},
          put_in(original, ["payload", "context", "type"], "project"),
          put_in(original, ["payload", "context", "id"], "")
        ] do
      assert %Req.Response{status: 422} = Req.post!(url, json: bad)
    end

    assert Repo.aggregate(RintoPMO.EventBus.Receipt, :count) == 0

    assert %{status: 422} =
             Req.post!(url <> "?source=multica", json: Map.delete(original, "source"))

    assert %{status: 400} =
             Req.post!(url, headers: [{"content-type", "application/json"}], body: "{")

    receipt = submit(url, original)

    assert %{status: 200, body: %{"receipt_id" => ^receipt, "duplicate" => true}} =
             Req.post!(url, json: original)

    assert %{status: 409} =
             Req.post!(url, json: put_in(original, ["payload", "agent_id"], "another"))

    other = submit(url, %{original | "source" => "pmo"})
    refute receipt == other
    assert %{success: 2} = Oban.drain_queue(queue: :default)
    assert %{"processing" => %{"state" => "no_match"}, "deliveries" => []} = status(receipt)
  end

  @tag :tmp_dir
  test "registered webhook and two bot bindings have independent receipts and retries", %{
    ingress: url,
    tmp_dir: dir
  } do
    receiver = receiver()
    configure_bots(dir)
    webhook = register(%{channel: "webhook", name: "Relay", destination_url: receiver})
    bot_a = register(%{channel: "feishu", bot_id: bot("A").id})
    bot_b = register(%{channel: "feishu", bot_id: bot("B").id})
    stub_feishu()
    first = rule([webhook])
    issue = event("issue")
    receipt = submit(url, issue)
    drain()

    assert_receive {:hook,
                    %{
                      "source" => "external/multica",
                      "payload" => %{"context" => %{"type" => "issue"}}
                    }, _}

    assert [%{"target_id" => ^webhook, "state" => "succeeded"}] = status(receipt)["deliveries"]
    refute_received {:card, _, _, _}

    update_rule(first, [webhook, bot_a, bot_b])
    chat = put_in(event("chat"), ["payload", "summary"], "")
    id = submit(url, chat)
    assert %{failure: 1} = drain()
    assert_receive {:hook, %{"type" => @type_name}, _}
    assert_receive {:card, "A", _, card}
    assert_receive {:card, "B", uuid, ^card}
    assert_url(card, "https://multica.example/chat/ctx-1")
    toggle(first, false)
    assert %{success: 1} = Oban.drain_queue(queue: :default, with_scheduled: true)
    assert_receive {:card, "B", ^uuid, ^card}
    results = Map.new(status(id)["deliveries"], &{&1["target_id"], {&1["state"], &1["attempts"]}})

    assert results == %{
             bot_a => {"succeeded", 1},
             bot_b => {"succeeded", 2},
             webhook => {"succeeded", 1}
           }

    assert %{status: 200} = Req.post!(url, json: chat)
    assert %{success: 0} = drain()
    refute_received {:card, _, _, _}
    refute_received {:hook, _, _}

    rule([bot_a])
    submit(url, %{issue | "event_id" => "another-issue"})
    drain()
    assert_receive {:card, "A", _, card}
    assert_url(card, "https://multica.example/issue/ctx-1")
  end

  @tag :tmp_dir
  test "two matching rules send to the same binding twice; manual retry preserves the failed delivery",
       %{ingress: url, tmp_dir: dir} do
    configure_bots(dir)
    # The first bot send is definitely refused. Automatic retries do not run for 403.
    stub_feishu(403)
    b = register(%{channel: "feishu", bot_id: bot("B").id})
    r1 = rule([b])
    r2 = rule([b])
    receipt = submit(url, event("issue"))
    drain()
    assert_receive {:card, "B", first, _}
    assert_receive {:card, "B", second, _}
    refute first == second
    deliveries = status(receipt)["deliveries"]
    [failed] = Enum.filter(deliveries, &(&1["state"] == "failed"))
    [succeeded] = Enum.filter(deliveries, &(&1["state"] == "succeeded"))
    assert Enum.sort([failed["rule_id"], succeeded["rule_id"]]) == Enum.sort([r1, r2])
    rid = failed["rule_id"]
    did = failed["delivery_id"]

    assert [%{"state" => "failed", "deliveries" => [%{"attempt_log" => [%{"number" => 1}]}]}] =
             history(rid)

    assert [%{"state" => "succeeded"}] = history(succeeded["rule_id"])
    toggle(rid, false)
    retry(succeeded["rule_id"], did, 404)
    retry(succeeded["rule_id"], succeeded["delivery_id"], 409)
    retry(rid, did, 202)
    retry(rid, did, 409)
    drain()
    assert_receive {:card, "B", ^did, _}
    refute_received {:card, _, _, _}

    assert [
             %{
               "state" => "succeeded",
               "deliveries" => [%{"attempt_log" => [%{"number" => 1}, %{"number" => 2}]}]
             }
           ] = history(rid)

    assert [%{"deliveries" => [%{"attempts" => 1}]}] = history(succeeded["rule_id"])
    rules = build_conn() |> authenticate() |> get(@base <> "/rules") |> json_response(200)
    assert Enum.all?(rules["rules"], &(&1["latest"]["succeeded"] == 1))
    assert %{status: 200} = Req.post!(url, json: event("issue"))
    assert %{success: 0} = drain()
  end

  @tag :tmp_dir
  test "bot deletion reports distinct enabled and disabled rule references", %{tmp_dir: dir} do
    configure_bots(dir)
    a = bot("A")
    target = register(%{channel: "feishu", bot_id: a.id})
    webhook = register(%{channel: "webhook", name: "Relay", destination_url: receiver()})
    enabled = rule([target, webhook], ["document.created", @type_name])
    disabled = rule([target, webhook])
    toggle(disabled, false)

    assert build_conn() |> delete(bot_path(a.id)) |> json_response(401)

    assert %{
             "code" => "bot_in_use",
             "details" => %{"in_flight" => false, "rules" => rules}
           } = delete_bot(a.id, 409)["error"]

    assert Map.new(rules, &{&1["id"], {&1["name"], &1["enabled"]}}) ==
             %{enabled => {"Rule", true}, disabled => {"Rule", false}}

    assert length(rules) == 2

    update_rule(enabled, [webhook])

    assert %{"details" => %{"rules" => [%{"id" => ^disabled, "enabled" => false}]}} =
             delete_bot(a.id, 409)["error"]

    assert {:ok, %Bot{state: "ready", open_id: "A", binding_version: 1}} = Notify.bot(a.id)
  end

  @tag :tmp_dir
  test "retirement refuses active bus work, then keeps terminal history without making the bot usable",
       %{ingress: ingress, tmp_dir: dir} do
    configure_bots(dir)
    stub_feishu(403)
    a = bot("A")
    b = bot("B")
    bot_id = b.id
    target = register(%{channel: "feishu", bot_id: bot_id})
    other = register(%{channel: "feishu", bot_id: a.id})
    rid = rule([target])
    receipt = submit(ingress, event("issue"))
    assert %{success: 1} = Oban.drain_queue(queue: :default)

    assert %{"code" => "bot_in_use", "details" => %{"in_flight" => true}} =
             delete_bot(bot_id, 409)["error"]

    update_rule(rid, [other])
    assert_in_flight(bot_id)
    assert %{cancelled: 1} = drain()
    assert_receive {:card, "B", delivery_id, _}

    # A terminal delivery is still in flight until its current job stops.
    job_id = Repo.get!(Delivery, delivery_id).job_id
    job = Repo.get!(Oban.Job, job_id)
    Repo.update!(Ecto.Changeset.change(job, state: "executing"))
    assert_in_flight(bot_id)
    Repo.update!(Ecto.Changeset.change(%{job | state: "executing"}, state: job.state))

    assert delete_bot(bot_id, 204) == ""
    assert_retired(bot_id, target, a.id, rid)

    assert [
             %{
               "deliveries" => [
                 %{
                   "delivery_id" => ^delivery_id,
                   "target_id" => ^target,
                   "state" => "failed",
                   "attempt_log" => [%{"number" => 1}]
                 }
               ]
             }
           ] = history(rid)

    assert [%{"target_id" => ^target, "state" => "failed"}] = status(receipt)["deliveries"]
    retry(rid, delivery_id, 409)
    assert %{success: 0} = drain()
    refute_received {:card, _, _, _}
  end

  @tag :tmp_dir
  test "a queued bot test prevents retirement; its receipt remains after deletion", %{
    tmp_dir: dir
  } do
    configure_bots(dir)
    stub_feishu()
    a = bot("A")
    path = bot_path(a.id)

    assert %{"test_id" => test_id} =
             build_conn()
             |> authenticate()
             |> post(path <> "/test", %{binding_version: 1})
             |> json_response(202)

    assert_in_flight(a.id)
    assert %{success: 1} = Oban.drain_queue(queue: :notify)
    assert_receive {:card, "A", ^test_id, _}
    assert delete_bot(a.id, 204) == ""

    assert %{"id" => ^test_id, "status" => "sent"} =
             build_conn() |> get("/notify/" <> test_id) |> json_response(200)

    assert build_conn()
           |> authenticate()
           |> post(path <> "/test", %{binding_version: 1})
           |> json_response(404)
  end

  test "webhook editing preserves the failed version; tests and future triggers use the new address",
       %{ingress: ingress} do
    url = receiver()
    id = register(%{channel: "webhook", name: "Old", destination_url: url <> "/reject"})
    rid = rule([id])
    submit(ingress, event("chat"))
    drain()

    assert [
             %{
               "deliveries" => [%{"delivery_id" => did, "version_id" => ^id, "state" => "failed"}]
             }
           ] = history(rid)

    root = @base <> "/targets/" <> id

    assert %{"id" => ^id, "version_id" => new_version} =
             build_conn()
             |> authenticate()
             |> put(root, %{name: "New", destination_url: url <> "?private=fixture"})
             |> json_response(200)

    refute new_version == id

    assert %{"succeeded" => true, "http_status" => 204} =
             build_conn() |> authenticate() |> post(root <> "/test") |> json_response(200)

    assert_receive {:hook, %{"test" => true, "test_id" => _}, _}
    response = build_conn() |> authenticate() |> get(@base <> "/targets")
    refute response.resp_body =~ "private=fixture"

    assert [
             %{
               "name" => "New",
               "id" => ^id,
               "rule_count" => 1,
               "last_test" => %{"succeeded" => true}
             }
           ] = json_response(response, 200)["targets"]

    retry(rid, did, 202)
    drain()
    assert [%{"deliveries" => [%{"version_id" => ^id, "attempt_log" => [a, b]}]}] = history(rid)
    for attempt <- [a, b], do: assert(attempt["detail"]["http_status"] == 400)
    receipt = submit(ingress, event("issue"))
    drain()

    assert [%{"target_id" => ^id, "version_id" => ^new_version, "state" => "succeeded"}] =
             status(receipt)["deliveries"]

    assert length(history(rid)) == 2
  end

  @tag :tmp_dir
  test "empty draft, first version with text and both publication outcomes", %{
    current_actor: actor,
    tmp_dir: dir
  } do
    stub_with(RintoPMO.ActorsMock, RintoPMO.Actors)
    insert(:actor, kind: :ai, default: true)
    stub_with(RintoPMO.AnnotationsMock, RintoPMO.Annotations)
    configure_bots(dir)
    stub_feishu()
    hook = register(%{channel: "webhook", name: "Relay", destination_url: receiver()})
    bot = register(%{channel: "feishu", bot_id: bot("A").id})
    rule([hook, bot], ["document.created", "document.published"])
    project = insert(:project)
    attrs = %{title: "Draft", actor_id: actor.id, project_id: project.id, kind: :general}
    {:ok, empty} = Documents.create_document(attrs)
    {:ok, doc} = Documents.create_document(Map.put(attrs, :markdown, "## One\n\nText"))
    drain()

    for document <- [empty, doc] do
      id = document.id

      assert_receive {:hook,
                      %{"type" => "document.created", "payload" => %{"document_id" => ^id}}, _}
    end

    for _ <- 1..2 do
      assert_receive {:card, "A", _, card}

      assert card_url(card) in Enum.map(
               [doc, empty],
               &("https://pmo.example/documents/" <> &1.id)
             )
    end

    refute_received {:hook, _, _}
    base = doc.latest_revision.id

    {:ok, %{proposals: [first]}} =
      Documents.propose_title(doc, %{base_revision_id: base, content: "Published"})

    block = hd(doc.latest_revision.blocks).block_id

    {:ok, %{proposals: [same]}} =
      Documents.propose_block(doc, %{
        base_revision_id: base,
        block_id: block,
        content: "## Agreed"
      })

    {:ok, direct} =
      Documents.create_revision(doc, %{
        base_revision_id: base,
        block_ops: [%{op: :update, block_id: block, actor_id: actor.id, content: "## Agreed"}]
      })

    commit = fn base, proposal ->
      Documents.commit_proposals(doc, %{
        base_revision_id: base,
        actor_id: actor.id,
        proposal_ids: [proposal]
      })
    end

    {:ok, %{result: :published, current_revision_id: revision}} = commit.(direct.id, first.id)

    {:ok, %{result: :already_applied}} = commit.(revision, same.id)
    drain()

    ids =
      for result <- ["published", "already_applied"] do
        assert_receive {:hook,
                        %{
                          "type" => "document.published",
                          "event_id" => id,
                          "payload" => %{"revision_id" => ^revision, "result" => ^result}
                        }, _}

        assert_receive {:card, "A", _, card}
        assert_url(card, "https://pmo.example/documents/" <> doc.id)
        id
      end

    assert length(Enum.uniq(ids)) == 2
    refute_received {:hook, _, _}
  end

  defp assert_in_flight(id) do
    assert %{
             "code" => "bot_delivery_in_flight",
             "details" => %{"rules" => [], "in_flight" => true}
           } =
             delete_bot(id, 409)["error"]
  end

  defp assert_retired(id, target, other_bot, rid) do
    assert build_conn() |> authenticate() |> get(bot_path(id)) |> json_response(404)

    assert %{"bots" => [%{"id" => ^other_bot, "state" => "ready"}]} =
             build_conn() |> authenticate() |> get("/api/v1/notify/bots") |> json_response(200)

    assert %{"targets" => [%{"bot_id" => ^other_bot}]} =
             build_conn() |> authenticate() |> get(@base <> "/targets") |> json_response(200)

    assert build_conn()
           |> authenticate()
           |> post(@base <> "/targets", %{channel: "feishu", bot_id: id})
           |> json_response(404)

    assert build_conn()
           |> authenticate()
           |> put(@base <> "/rules/" <> rid, %{
             name: "Not allowed",
             enabled: true,
             events: [@type_name],
             target_ids: [target]
           })
           |> json_response(422)

    assert %Bot{secret: <<>>, open_id: nil, deleted_at: %DateTime{}} = Repo.get!(Bot, id)
  end

  defp bot_path(id), do: "/api/v1/notify/bots/" <> id

  defp delete_bot(id, status) do
    response = build_conn() |> authenticate() |> delete(bot_path(id))
    if status == 204, do: response(response, 204), else: json_response(response, status)
  end

  defp event(kind),
    do: %{
      "source" => "multica",
      "type" => @type_name,
      "event_id" => kind,
      "payload" => %{"context" => %{"type" => kind, "id" => "ctx-1"}, "agent_id" => "agent-1"}
    }

  defp register(attrs),
    do:
      build_conn()
      |> authenticate()
      |> post(@base <> "/targets", attrs)
      |> json_response(201)
      |> Map.fetch!("id")

  defp rule(ids, events \\ [@type_name]) do
    build_conn()
    |> authenticate()
    |> post(@base <> "/rules", %{name: "Rule", enabled: true, events: events, target_ids: ids})
    |> json_response(201)
    |> Map.fetch!("id")
  end

  defp update_rule(id, ids),
    do:
      build_conn()
      |> authenticate()
      |> put(@base <> "/rules/" <> id, %{
        name: "Edited",
        enabled: true,
        events: [@type_name],
        target_ids: ids
      })
      |> json_response(200)

  defp toggle(id, enabled),
    do:
      build_conn()
      |> authenticate()
      |> patch(@base <> "/rules/" <> id, %{enabled: enabled})
      |> json_response(200)

  defp history(id),
    do:
      build_conn()
      |> authenticate()
      |> get(@base <> "/rules/#{id}/history")
      |> json_response(200)
      |> Map.fetch!("triggers")

  defp retry(id, delivery, code),
    do:
      build_conn()
      |> authenticate()
      |> post(@base <> "/rules/#{id}/deliveries/#{delivery}/retry")
      |> json_response(code)

  defp status(id),
    do: build_conn() |> authenticate() |> get(@base <> "/receipts/" <> id) |> json_response(200)

  defp submit(url, body) do
    assert %{status: 202, body: %{"receipt_id" => id, "duplicate" => false}} =
             Req.post!(url, json: body)

    id
  end

  defp drain, do: Oban.drain_queue(queue: :default, with_recursion: true)

  defp receiver do
    parent = self()

    plug = fn conn, _ ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        parent,
        {:hook, Jason.decode!(body), Plug.Conn.get_req_header(conn, "idempotency-key")}
      )

      Plug.Conn.send_resp(conn, if(conn.request_path == "/recv/reject", do: 400, else: 204), "")
    end

    pid =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit, ip: {127, 0, 0, 1}, port: 0, plug: plug, startup_log: false},
          id: :receiver
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}/recv"
  end

  defp configure_bots(dir) do
    key = Path.join(dir, "key")
    File.write!(key, Base.encode64(:crypto.strong_rand_bytes(32)))
    File.chmod!(key, 0o600)
    old = Application.get_env(:rinto_pmo, Notify, [])
    links = Application.fetch_env!(:rinto_pmo, :event_links)

    Application.put_env(:rinto_pmo, :event_links, %{
      "document" => "https://pmo.example/documents/",
      "chat" => "https://multica.example/chat/",
      "issue" => "https://multica.example/issue/"
    })

    Application.put_env(:rinto_pmo, Notify,
      enabled: true,
      key_file: key,
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      Application.put_env(:rinto_pmo, Notify, old)
      Application.put_env(:rinto_pmo, :event_links, links)
    end)
  end

  defp bot(name) do
    {:ok, secret} = Vault.seal("fixture", name)

    Repo.insert!(%Bot{
      name: name,
      app_id: name,
      secret: secret,
      open_id: name,
      brand: "feishu",
      state: "ready",
      binding_version: 1
    })
  end

  defp stub_feishu(failure \\ 429) do
    parent = self()
    counter = start_supervised!({Agent, fn -> 0 end})
    Req.Test.set_req_test_to_shared()

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/open-apis/auth/v3/tenant_access_token/internal" ->
          Req.Test.json(conn, %{code: 0, tenant_access_token: "fixture", expire: 3600})

        "/open-apis/im/v1/messages" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          %{"uuid" => uuid, "receive_id" => bot, "content" => card} = Jason.decode!(body)
          send(parent, {:card, bot, uuid, Jason.decode!(card)})

          message_result(conn, bot, counter, failure)
      end
    end)
  end

  defp message_result(conn, bot, counter, failure) do
    if bot == "B" and Agent.get_and_update(counter, &{&1, &1 + 1}) == 0,
      do: conn |> put_status(failure) |> Req.Test.json(%{}),
      else: Req.Test.json(conn, %{code: 0, data: %{message_id: "om-fake"}})
  end

  defp assert_url(card, url), do: assert(card_url(card) == url)

  defp card_url(card) do
    [%{"tag" => "div"}, %{"tag" => "action", "actions" => [button]}] = card["elements"]
    assert Enum.sort(Map.keys(button)) == ~w(tag text url)
    button["url"]
  end
end
