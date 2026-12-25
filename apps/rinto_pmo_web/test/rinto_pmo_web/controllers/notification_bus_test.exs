defmodule RintoPMOWeb.NotificationBusTest do
  use RintoPMOWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias RintoPMO.{Documents, EventBus, Notify, Repo, Requirements}
  alias RintoPMO.Documents.WorkingCopies
  alias RintoPMO.EventBus.{BotChannel, Deliver, Delivery, ProcessEvent, Receipt, Rule, Target}
  alias RintoPMO.Knowledge.{Facts, Habits}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Notify.{Bot, CredentialMigration, Onboarding, Registration}

  @base "/api/v1/notifications"
  @type_name "agent.notification"
  @gitea_started "gitea.workflow_run.started"
  @gitea_completed "gitea.workflow_run.completed"
  @gitea_fixture Path.expand("../../fixtures/gitea_workflow_run.json", __DIR__)

  setup context do
    plug = if context[:framing], do: observe_transport(self()), else: RintoPMOWeb.Endpoint

    server =
      start_supervised!({Bandit, ip: {127, 0, 0, 1}, port: 0, startup_log: false, plug: plug})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    origin = "http://127.0.0.1:#{port}"
    path = if context[:empty_sources], do: "", else: named_inbound_webhook("Default")["path"]
    %{ingress: origin <> path}
  end

  test "inbound debug logs never contain Agent card content", %{ingress: url} do
    marker = "private-card-" <> Ecto.UUID.generate()
    body = put_in(event("log"), ["payload", "card", "header", "title", "content"], marker)
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    log =
      capture_log(fn ->
        assert %{status: 202} = Req.post!(url, json: body)
        assert %{status: 200} = Req.post!(url, json: body)
        assert %{status: 409} = Req.post!(url, json: event("log"))
        assert %{status: 422} = Req.post!(url, json: body, headers: [{"x-gitea-event", "push"}])
      end)

    assert log =~ "bus_inbound_webhooks"
    refute log =~ marker
  end

  test "only the plural JSON endpoint admits unambiguous requests", %{ingress: url} do
    event = event("issue")
    assert %{status: 404} = Req.post!(inbound_url(url, "/webhook"), json: event)

    assert %{status: 400, body: %{"error" => %{"code" => "invalid_json"}}} =
             Req.post!(url, headers: [{"content-type", "application/json"}], body: "{")

    for raw <- [
          "[]",
          "null",
          "42",
          ~s({"source":"x","source":"multica"}),
          ~s({"payload":{"card":1,"card":2}})
        ] do
      assert %{status: 422, body: %{"error" => %{"code" => "invalid_fields"}}} =
               Req.post!(url,
                 body: raw,
                 headers: [{"content-type", "application/json"}, {"x-gitea-event", "push"}]
               )
    end

    assert %{status: 422} = Req.post!(url, form: [source: "multica"])

    assert %{status: 422} =
             Req.post!(url, body: Jason.encode!(event), headers: [{"content-type", "text/plain"}])

    assert %{status: 422, body: %{"error" => %{"code" => "unknown_event"}}} =
             Req.post!(url, json: %{event | "type" => "conversation.stage_completed"})

    for {body, headers, reason} <- [
          {Map.delete(event, "source"), [], "missing"},
          {%{}, [{"x-gitea-event", " "}], "missing"},
          {event, [{"x-gitea-delivery", "id"}], "conflict"},
          {event, [{"x-gitea-event", "workflow_job"}], "conflict"},
          {%{"type" => "conversation.stage_completed"}, [{"x-gitea-event", "push"}], "conflict"},
          {%{"action" => "queued", "source" => "multica"}, [{"x-gitea-event", "workflow_run"}],
           "conflict"},
          {%{}, [{"x-gitea-event", "push, workflow_run"}], "conflict"},
          {%{}, [{"x-gitea-event", "push"}, {"x-gitea-event", "workflow_run"}], "conflict"}
        ] do
      assert %{status: 422, body: %{"error" => %{"details" => %{"protocol" => ^reason}}}} =
               Req.post!(url <> "?source=multica", headers: headers, json: body)
    end

    assert %{status: 404} = gitea_post(url <> "x", %{}, "push")
    assert_no_gitea_notification()

    large =
      Map.put(gitea_event("in_progress"), "extra", %{
        "source" => "multica",
        "padding" => String.duplicate("x", 17_000)
      })

    submit_gitea(url, large)

    for id <- ["1", String.duplicate("中", 170) <> "  "] do
      receipt = submit(url, %{event | "event_id" => id})
      assert status(receipt)["original_event_id"] == id
    end
  end

  test "lookup counts receipts, not joined deliveries, across all domains", %{ingress: url} do
    setup_targets =
      for label <- [:x, :y],
          do:
            register(%{
              channel: "webhook",
              name: to_string(label),
              destination_url: receiver(label)
            })

    rule_id = rule(setup_targets)
    a = Path.basename(url)
    b = inbound_webhook()
    gitea = submit_gitea(url, gitea_event("in_progress"))
    %{"event_id" => key, "original_event_id" => original} = status(gitea)
    assert String.ends_with?(original, ":" <> @gitea_started)
    source = "external/multica"
    event = event(key)
    assert {:error, :not_found} = EventBus.lookup({source, key})
    first = submit(url, event)
    assert %{success: 4} = drain()
    assert {:ok, %{receipt_id: ^first, deliveries: [_, _]}} = EventBus.lookup({source, key})
    assert {:ok, %{receipt_id: ^gitea}} = EventBus.lookup({a, "external/gitea", key})
    assert [trigger] = history(rule_id)

    assert %{"rules" => [%{"latest" => latest}]} =
             build_conn() |> authenticate() |> get(@base <> "/rules") |> json_response(200)

    fields =
      ~w(receipt_id event_id original_event_id inbound_webhook_id inbound_webhook_name source type)

    identity = Map.take(status(first), fields)
    assert Map.take(trigger, fields) == identity
    assert Map.take(latest, fields) == identity

    second = submit(inbound_url(url, b), event)
    assert {:error, :ambiguous} = EventBus.lookup({source, key})
    assert {:ok, %{receipt_id: ^first}} = EventBus.lookup({a, source, key})

    assert {:ok, %{receipt_id: ^second, deliveries: []}} =
             EventBus.lookup({Path.basename(b), source, key})

    assert length(status(first)["deliveries"]) == 2
    assert status(second)["deliveries"] == []

    # A legacy declaration shares the source, not the named receipt's key.
    Repo.update_all(from(r in Receipt, where: r.id == ^second), set: [inbound_webhook_id: nil])
    assert {:error, :ambiguous} = EventBus.lookup({source, key})
    assert {:ok, %{receipt_id: ^second}} = EventBus.lookup({nil, source, key})
    assert submit(inbound_url(url, b), event) not in [first, second]
    assert %{status: 200, body: %{"receipt_id" => ^first}} = Req.post!(url, json: event)
  end

  test "historical Gitea hashes replay without claiming an unknown address", %{ingress: url} do
    start = gitea_event("in_progress")
    id = submit_gitea(url, start)
    other = Path.basename(inbound_webhook())
    query = from(r in Receipt, where: r.id == ^id)
    Repo.update_all(query, set: [inbound_webhook_id: other])
    assert %{status: 409} = gitea_post(url, start, "workflow_run")
    Repo.update_all(query, set: [inbound_webhook_id: nil])
    assert %{status: 200, body: %{"receipt_id" => ^id}} = gitea_post(url, start, "workflow_run")

    assert %{status: 409} =
             gitea_post(url, put_in(start, ["workflow", "name"], "changed"), "workflow_run")

    assert %{success: 1} = drain()

    assert %{
             "inbound_webhook_id" => nil,
             "inbound_webhook_name" => nil,
             "processing" => %{"state" => "no_match"}
           } = status(id)
  end

  test "global, A-only and A+B subscriptions stay isolated on new address C", %{ingress: url} do
    a = Path.basename(url)
    b = Path.basename(inbound_webhook())
    types = [@gitea_started, @gitea_completed, @type_name]

    for {label, addresses} <- [old: [], single: [a], both: [a, b]] do
      target =
        register(%{channel: "webhook", name: to_string(label), destination_url: receiver(label)})

      if addresses == [] do
        for type <- types do
          Repo.insert!(%Rule{
            type: type,
            source: EventBus.Routing.source(type),
            target_id: target
          })
        end
      else
        scoped_rule(for(id <- addresses, type <- types, do: %{source_id: id, type: type}), [
          target
        ])
      end
    end

    c = Path.basename(inbound_webhook())

    for {id, expected} <- [{a, [:both, :single]}, {b, [:both]}, {c, []}] do
      endpoint = inbound_url(url, "/webhooks/" <> id)

      for submit <- [
            fn -> submit_gitea(endpoint, gitea_event("in_progress")) end,
            fn -> submit_gitea(endpoint, gitea_event("completed", "success")) end,
            fn -> submit(endpoint, event("same")) end
          ] do
        receipt = submit.()
        assert %{failure: 0} = drain()
        report = status(receipt)
        assert report["inbound_webhook_id"] == id
        assert length(report["deliveries"]) == length(expected)

        assert report["processing"]["state"] ==
                 if(expected == [], do: "no_match", else: "matched")

        labels =
          for _ <- expected do
            assert_receive {:hook, label, _, [_]}
            label
          end

        assert Enum.sort(labels) == expected
        refute_received {:hook, _, _, _}
      end
    end
  end

  test "pre-revision PMO subscriptions remain readable and routable, not writable" do
    target = register(%{channel: "webhook", name: "legacy", destination_url: receiver(:old)})

    for type <-
          ~w(fact.created habit.created skill.created skill.updated skill.source_review_needed) do
      id = rule([target], ["document.created", "document.published"])
      path = @base <> "/rules/" <> id
      # Restore the saved selector and unprocessed receipt shape from before RINTO-186.
      Repo.update_all(from(r in Rule, where: r.rule_id == ^id and r.type == "document.published"),
        set: [type: type]
      )

      {:ok, :ok} =
        Repo.transact(fn ->
          {:ok,
           EventBus.record_document("document.published", %{"document_id" => Ecto.UUID.generate()})}
        end)

      r = Repo.get_by!(Receipt, type: "document.published")
      Repo.update!(Ecto.Changeset.change(r, type: type))
      toggle(id, false)

      %{"rules" => rows} =
        build_conn() |> authenticate() |> get(@base <> "/rules") |> json_response(200)

      row = Enum.find(rows, &(&1["id"] == id))
      assert %{"source" => "pmo", "source_id" => nil, "type" => type} in row["inputs"]
      assert row["events"] == ["document.created", type]
      assert row["retired_inputs"] == []
      assert row["target_ids"] == [target]
      refute row["enabled"]
      toggle(id, true)
      assert %{success: 2, failure: 0} = drain()
      assert_receive {:hook, :old, %{"source" => "pmo", "type" => ^type}, [_]}
      assert [%{"type" => ^type, "deliveries" => [%{"target_id" => ^target}]}] = history(id)
      assert build_conn() |> authenticate() |> delete(path) |> json_response(409)

      attrs = %{name: "replacement", enabled: true, target_ids: [target]}

      for selectors <- [%{events: [type]}, %{inputs: [%{source_id: nil, type: type}]}] do
        invalid = Map.merge(attrs, selectors)

        assert build_conn()
               |> authenticate()
               |> post(@base <> "/rules", invalid)
               |> json_response(422)

        assert build_conn() |> authenticate() |> put(path, invalid) |> json_response(422)
      end

      replacement = Map.put(attrs, :inputs, [%{source_id: nil, type: "document.created"}])

      assert %{"events" => ["document.created"]} =
               build_conn() |> authenticate() |> put(path, replacement) |> json_response(200)

      assert [%{"type" => ^type}] = history(id)
    end
  end

  test "skill-only enabled rules remain readable, toggleable, and replaceable without retired_inputs" do
    target = register(%{channel: "webhook", name: "skill-only", destination_url: receiver(:old)})
    id = rule([target], ["document.created"])
    path = @base <> "/rules/" <> id

    Repo.update_all(from(r in Rule, where: r.rule_id == ^id), set: [type: "skill.created"])

    %{"rules" => rows} =
      build_conn() |> authenticate() |> get(@base <> "/rules") |> json_response(200)

    row = Enum.find(rows, &(&1["id"] == id))
    assert row["enabled"] == true
    assert row["retired_inputs"] == []
    assert row["events"] == ["skill.created"]
    assert row["inputs"] == [%{"source" => "pmo", "source_id" => nil, "type" => "skill.created"}]

    toggle(id, false)
    toggle(id, true)

    replacement = %{
      name: "replaced",
      enabled: true,
      inputs: [%{source_id: nil, type: "document.created"}],
      target_ids: [target]
    }

    assert %{"events" => ["document.created"], "retired_inputs" => []} =
             build_conn() |> authenticate() |> put(path, replacement) |> json_response(200)

    for type <- ~w(skill.created skill.updated skill.source_review_needed) do
      assert {:error, :rejected} =
               BotChannel.send_event(target, Ecto.UUID.generate(), %{
                 source: "pmo",
                 type: type,
                 payload: %{"resource_id" => Ecto.UUID.generate(), "change" => "created"}
               })
    end
  end

  test "incomplete input and target pairs cannot be widened by reading, saving or enabling" do
    [x, y] =
      for label <- [:x, :y],
          do:
            register(%{
              channel: "webhook",
              name: to_string(label),
              destination_url: receiver(label)
            })

    id = rule([x, y], [@type_name, "document.created"])
    path = @base <> "/rules/" <> id
    toggle(id, false)

    Repo.update_all(
      from(r in Rule,
        where: r.rule_id == ^id and r.type == "document.created" and r.target_id == ^y
      ),
      set: [target_id: x]
    )

    # Duplicate X hides missing Y from COUNT(*), not a comparison of actual pairs.
    assert build_conn() |> authenticate() |> get(@base <> "/rules") |> json_response(422)
    assert build_conn() |> authenticate() |> patch(path, %{enabled: true}) |> json_response(422)

    assert build_conn()
           |> authenticate()
           |> put(path, %{
             name: "Unsafe",
             enabled: true,
             inputs: inputs_for([@type_name, "document.created"]),
             target_ids: [x, y]
           })
           |> json_response(422)

    toggle(id, false)
    assert Repo.aggregate(Rule, :count) == 4
  end

  test "retired-only rules stay disabled, while their old delivery is read-only", %{ingress: url} do
    target =
      register(%{
        channel: "webhook",
        name: "Errors",
        destination_url: receiver(nil, fn -> 400 end)
      })

    id = rule([target])
    receipt = submit(url, event("retired"))
    drain()
    [%{"delivery_id" => delivery, "state" => "failed"}] = status(receipt)["deliveries"]
    path = @base <> "/rules/" <> id
    toggle(id, false)
    attrs = [type: "conversation.stage_completed", inbound_webhook_id: nil]
    Repo.update_all(from(r in Receipt, where: r.id == ^receipt), set: attrs)
    Repo.update_all(from(r in Rule, where: r.rule_id == ^id), set: [{:enabled, false} | attrs])
    assert build_conn() |> authenticate() |> patch(path, %{enabled: true}) |> json_response(422)

    assert %{"rules" => [%{"retired_inputs" => [%{"source_id" => nil}], "enabled" => false}]} =
             build_conn() |> authenticate() |> get(@base <> "/rules") |> json_response(200)

    assert %{"error" => %{"code" => "not_retryable"}} = retry(id, delivery, 409)

    assert %{"enabled" => false, "retired_inputs" => []} =
             build_conn()
             |> authenticate()
             |> put(path, %{
               name: "Explicit",
               enabled: false,
               inputs: inputs_for([@type_name]),
               target_ids: [target]
             })
             |> json_response(200)

    assert [
             %{
               "receipt_id" => ^receipt,
               "type" => "conversation.stage_completed",
               "inbound_webhook_id" => nil
             }
           ] = history(id)

    assert %{"accepted_event" => nil} = status(receipt)
    assert %{success: 0} = drain()
  end

  describe "agent.notification" do
    test "stores the envelope before routing and retains it without a matching rule", %{
      ingress: url
    } do
      cleanup = agent_event("cleanup")
      body_only = update_in(cleanup, ["payload", "card"], &Map.delete(&1, "header"))
      title_only = update_in(cleanup, ["payload", "card"], &Map.delete(&1, "body"))

      for event <- [
            cleanup,
            agent_event("link"),
            %{body_only | "event_id" => "body-only"},
            %{title_only | "event_id" => "title-only"}
          ] do
        response = Req.post!(url, json: event)
        id = accepted_receipt(response)
        path = @base <> "/receipts/" <> id
        assert Req.Response.get_header(response, "location") == [path]
        receipt = Repo.get!(Receipt, id)
        assert receipt.source == "external/multica"
        assert receipt.payload == event["payload"]
        assert %{"processing" => %{"state" => "pending"}, "accepted_event" => ^event} = status(id)

        assert %{success: 1} = drain()
        conn = build_conn() |> authenticate() |> get(path)
        assert get_resp_header(conn, "cache-control") == ["no-store"]

        assert %{
                 "processing" => %{"state" => "no_match"},
                 "deliveries" => [],
                 "accepted_event" => ^event
               } = json_response(conn, 200)
      end
    end

    test "protects raw JSON even when a receipt exists", %{ingress: url} do
      event = agent_event("cleanup")
      id = submit(url, event)
      path = @base <> "/receipts/" <> id

      for conn <- [build_conn(), put_req_header(build_conn(), "authorization", "Bearer wrong")] do
        response = get(conn, path)
        assert get_resp_header(response, "cache-control") == ["no-store"]
        assert %{"error" => "unauthorized"} = json_response(response, 401)
        refute response.resp_body =~ event["event_id"]
      end

      for missing <- ["not-a-uuid", Ecto.UUID.generate()] do
        conn = build_conn() |> authenticate() |> get(@base <> "/receipts/" <> missing)
        assert get_resp_header(conn, "cache-control") == ["no-store"]
        assert %{"error" => %{"code" => "not_found"}} = json_response(conn, 404)
      end

      assert %{"accepted_event" => nil} = status(submit_gitea(url, gitea_event("in_progress")))
      Repo.update_all(from(r in Receipt, where: r.id == ^id), set: [failed: true])
      assert %{"processing" => %{"state" => "failed"}, "accepted_event" => ^event} = status(id)
      Repo.update_all(from(r in Receipt, where: r.id == ^id), set: [source: "external/other"])
      assert %{"accepted_event" => nil} = status(id)
    end

    test "rejects invalid declarations before reserving a key", %{ingress: url} do
      event = agent_event("cleanup")
      callback = %{"tag" => "button", "behaviors" => [%{"type" => "callback"}]}

      nested = %{
        "tag" => "column_set",
        "columns" => [%{"tag" => "column", "elements" => [callback]}]
      }

      for {payload, reason} <- [
            {%{}, "missing"},
            {%{"card" => nil}, "not_object"},
            {Map.put(event["payload"], "target_id", "bot"), "unexpected_field"},
            {%{"card" => %{"schema" => "2.0"}}, "empty_card"},
            {%{"card" => %{"schema" => "2.0", "body" => %{"elements" => [nested]}}},
             "callback_not_supported"},
            {put_in(event["payload"], ["card", "header", "title", "content"], "a\0b"),
             "invalid_json"}
          ] do
        assert %{
                 status: 422,
                 body: %{
                   "error" => %{"code" => "invalid_fields", "details" => %{"card" => ^reason}}
                 }
               } =
                 Req.post!(url, json: %{event | "payload" => payload})
      end

      for {bad, code} <- [
            {Map.put(event, "bot", "B"), "invalid_fields"},
            {Map.delete(event, "type"), "invalid_fields"},
            {%{event | "source" => "external/multica"}, "invalid_fields"},
            {%{event | "type" => "bogus"}, "unknown_event"},
            {%{event | "event_id" => " "}, "invalid_fields"},
            {%{event | "event_id" => String.duplicate("a", 513)}, "invalid_event_id"},
            {%{event | "event_id" => "a\0b"}, "invalid_event_id"},
            {Map.put(event, "target_id", "test"), "invalid_fields"}
          ] do
        assert %{status: 422, body: %{"error" => %{"code" => ^code} = error}} =
                 Req.post!(url, json: bad)

        refute Map.has_key?(error, "details")
      end

      refute Repo.exists?(Receipt)
      refute Repo.exists?(Oban.Job)
    end

    for framing <- [:content_length, :chunked] do
      @tag framing: framing
      test "16 KiB HTTP/1.1 boundary and keep-alive via #{framing}", context do
        event = agent_event("cleanup")

        request =
          Req.new(
            url: context.ingress,
            headers: [{"content-type", "application/json"}],
            retry: false,
            finch: [size: 1]
          )

        # A client reconnect would hide a broken drain after either kind of overflow.
        {peer, response} = post_sized(request, event, context.framing, 16_383)
        accepted_receipt(response)

        for {overflow, next_size} <- [{16_385, 16_384}, {16_386, 512}] do
          assert {^peer, %{status: 422, body: %{"error" => error}}} =
                   post_sized(request, event, context.framing, overflow)

          assert error["code"] == "invalid_fields"
          refute Map.has_key?(error, "details")

          assert {^peer, next} = post_sized(request, event, context.framing, next_size)
          accepted_receipt(next)
        end

        assert Repo.aggregate(Receipt, :count) == 3
        assert Repo.aggregate(Oban.Job, :count) == 3
      end
    end

    test "address rule fans out unmodified cards and preserves history on replay", %{
      ingress: url
    } do
      configure_bots()
      hook = register(%{channel: "webhook", name: "Relay", destination_url: receiver()})
      target = register(%{channel: "feishu", bot_id: bot("A").id})
      stub_feishu()
      events = build_conn() |> authenticate() |> get(@base <> "/events") |> json_response(200)
      assert %{"type" => "agent.notification", "source" => "external/multica"} in events["events"]

      inputs = [%{"source_id" => Path.basename(url), "type" => @type_name}]
      expected = [Map.put(hd(inputs), "source", "external/multica")]

      assert %{"id" => rule, "inputs" => ^expected, "events" => [], "retired_inputs" => []} =
               scoped_rule(inputs, [target, hook])

      assert %{
               "rules" => [
                 %{"id" => ^rule, "inputs" => ^expected, "enabled" => true, "target_ids" => ids}
               ]
             } =
               build_conn() |> authenticate() |> get(@base <> "/rules") |> json_response(200)

      assert Enum.sort(ids) == Enum.sort([target, hook])

      for event <- [agent_event("cleanup"), agent_event("link")] do
        card = event["payload"]["card"]
        envelope = %{event | "source" => "external/multica"}
        id = submit(url, event)
        refute_received {:card, _, _, _}
        assert %{success: 3} = drain()
        assert_receive {:card, "A", uuid, ^card}
        assert_receive {:hook, ^envelope, _}
        refute_received {:patch_card, _, _}

        assert %{
                 "accepted_event" => ^event,
                 "processing" => %{"state" => "matched"},
                 "deliveries" => rows
               } =
                 status(id)

        assert length(rows) == 2

        assert Enum.all?(
                 rows,
                 &(&1["state"] == "succeeded" and not Map.has_key?(&1, "attempt_log"))
               )

        assert Enum.any?(rows, &(&1["delivery_id"] == uuid and &1["target_id"] == target))

        [latest | _] = history(rule)
        assert latest["receipt_id"] == id
        refute Map.has_key?(latest, "accepted_event")
        assert Enum.all?(latest["deliveries"], &(length(&1["attempt_log"]) == 1))

        # Change object order on the wire without changing array order.
        reordered = card |> Enum.sort(:desc) |> Jason.OrderedObject.new()
        replay = Req.post!(url, json: put_in(event, ["payload", "card"], reordered))
        assert %{status: 200, body: %{"receipt_id" => ^id, "duplicate" => true}} = replay
        assert Req.Response.get_header(replay, "location") == [@base <> "/receipts/" <> id]
        assert %{success: 0} = drain()
        assert status(id)["deliveries"] == rows
        refute_received {:card, _, _, _}
        refute_received {:hook, _, _}
      end
    end

    test "content and type participate in the digest but not the event key", %{ingress: url} do
      agent = agent_event("link")
      conversation = %{agent | "type" => "conversation.stage_completed"}
      elements = ["payload", "card", "body", "elements"]
      link = elements ++ [Access.at(1), "behaviors", Access.at(0), "default_url"]
      id = submit(url, agent)

      for conflict <- [
            put_in(agent, link, "https://other.example"),
            update_in(agent, elements, &Enum.reverse/1)
          ] do
        assert %{status: 409, body: %{"error" => %{"code" => "idempotency_conflict"}}} =
                 Req.post!(url, json: conflict)
      end

      assert status(id)["accepted_event"] == agent
      assert %{status: 422} = Req.post!(url, json: conversation)
    end

    for {failure, terminal, attempts} <- [
          {400, "failed", 1},
          {429, "failed", 5},
          {503, "unconfirmed", 5},
          {:timeout, "unconfirmed", 5},
          {:once, "succeeded", 2}
        ] do
      @tag failure: failure, terminal: terminal, attempts: attempts
      test "keeps the card readable across Feishu #{failure}", context do
        configure_bots()
        target = register(%{channel: "feishu", bot_id: bot("B").id})
        stub_feishu(if(context.failure == :once, do: 429, else: {:always, context.failure}))
        rule([target], ["agent.notification"])
        event = agent_event("link")
        id = submit(context.ingress, event)
        assert %{success: 1} = Oban.drain_queue(queue: :default)
        assert %{"deliveries" => [%{"delivery_id" => uuid}]} = status(id)

        for n <- 1..context.attempts do
          Oban.drain_queue(queue: :default, with_scheduled: true)
          assert_receive {:card, "B", ^uuid, card}
          assert card == event["payload"]["card"]
          assert %{"accepted_event" => ^event, "deliveries" => [row]} = status(id)
          assert row["attempts"] == n
          assert row["state"] == if(n == context.attempts, do: context.terminal, else: "retrying")
          assert row["uncertain"] == (context.terminal == "unconfirmed")
        end

        refute_received {:patch_card, _, _}
      end
    end
  end

  defp observe_transport(owner) do
    fn conn, _opts ->
      send(
        owner,
        {:transport, get_peer_data(conn).port, get_http_protocol(conn),
         get_req_header(conn, "content-length"), get_req_header(conn, "transfer-encoding")}
      )

      RintoPMOWeb.Endpoint.call(conn, RintoPMOWeb.Endpoint.init([]))
    end
  end

  defp post_sized(request, event, framing, size) do
    json = Jason.encode!(%{event | "event_id" => Ecto.UUID.generate()})
    padding = String.duplicate(" ", size - byte_size(json))

    {body, length, encoding} =
      case framing do
        :content_length -> {json <> padding, [Integer.to_string(size)], []}
        :chunked -> {Stream.map([json, padding], & &1), [], ["chunked"]}
      end

    response = Req.post!(request, body: body)
    assert_receive {:transport, port, :"HTTP/1.1", ^length, ^encoding}
    {port, response}
  end

  defp agent_event(name) do
    Path.expand("../../fixtures/agent_#{name}.json", __DIR__) |> File.read!() |> Jason.decode!()
  end

  test "only management can create distinct inbound addresses; unknown IDs never admit", %{
    ingress: url
  } do
    path = @base <> "/inbound-webhooks"

    assert build_conn() |> post(path, %{name: "CI"}) |> json_response(401)
    assert build_conn() |> get(path) |> json_response(401)

    for attrs <- [
          %{},
          %{source: "multica"},
          %{source: "gitea", id: Ecto.UUID.generate()},
          %{name: "  "},
          %{name: nil},
          %{name: String.duplicate("甲", 86)},
          %{source: "gitea", name: "A"},
          %{name: "A", supported_events: [@gitea_started]}
        ] do
      assert %{"error" => %{"code" => "invalid_fields"}} =
               build_conn() |> authenticate() |> post(path, attrs) |> json_response(422)
    end

    first = inbound_webhook()
    second = inbound_webhook()
    refute first == second

    body = gitea_event("in_progress")

    for id <- ["bad-id", Ecto.UUID.generate()] do
      assert %{status: 404, body: %{"error" => %{"code" => "not_found"}}} =
               gitea_post(
                 inbound_url(url, "/webhooks/#{id}?id=#{Path.basename(first)}"),
                 Map.put(body, "id", Path.basename(second)),
                 "workflow_run"
               )
    end

    assert %{status: 422} = Req.post!(inbound_url(url, first), json: body)
    assert %{status: 404} = Req.post!(inbound_url(url, "/webhooks/unknown"), json: event("issue"))
    assert_no_gitea_notification()

    # Identical Gitea run IDs can occur in two configured sources.
    refute submit_gitea(inbound_url(url, first), body) ==
             submit_gitea(inbound_url(url, second), body)
  end

  @tag :empty_sources
  test "management lists named sources and the same copyable sender URLs without minting new addresses",
       %{ingress: ingress} do
    origin = configure_ingress_origin(ingress)

    assert listed_inbound_webhooks() == []
    legacy_path = inbound_webhook()
    a = named_inbound_webhook("  前端 CI  ")
    b = named_inbound_webhook("后端 CI")

    assert a["name"] == "前端 CI"
    assert b["name"] == "后端 CI"
    refute a["id"] == b["id"]
    refute a["url"] == b["url"]

    for webhook <- [a, b] do
      refute Map.has_key?(webhook, "source")
      assert webhook["path"] == "/webhooks/" <> webhook["id"]
      assert webhook["url"] == origin <> webhook["path"]

      assert Enum.sort(webhook["supported_events"]) == [
               @type_name,
               @gitea_completed,
               @gitea_started
             ]
    end

    assert [legacy, ^a, ^b] = listed_inbound_webhooks()
    assert legacy["path"] == legacy_path
    assert legacy["url"] == origin <> legacy_path
    assert legacy["name"] == "CI"
    assert listed_inbound_webhooks() == [legacy, a, b]
  end

  @tag :empty_sources
  test "source and event pairs isolate equal types and fan out to all rule targets", %{
    ingress: ingress
  } do
    configure_ingress_origin(ingress)
    a = named_inbound_webhook("A")
    b = named_inbound_webhook("B")
    dev = register(%{channel: "webhook", name: "Dev", destination_url: receiver(:dev)})
    qa = register(%{channel: "webhook", name: "QA", destination_url: receiver(:qa)})
    start_inputs = [selector(a, @gitea_started)]
    fanout_inputs = [selector(a, @gitea_completed), selector(b, @gitea_started)]

    assert %{"id" => start_rule, "events" => [], "inputs" => [%{"source" => "external/gitea"}]} =
             scoped_rule(start_inputs, [dev])

    assert %{"id" => fanout_rule, "events" => [], "inputs" => saved, "target_ids" => targets} =
             scoped_rule(fanout_inputs ++ fanout_inputs, [dev, qa, qa])

    assert MapSet.new(saved, &Map.delete(&1, "source")) == MapSet.new(fanout_inputs)
    assert length(saved) == 2
    assert Enum.sort(targets) == Enum.sort([dev, qa])

    start = gitea_event("in_progress")
    finish = gitea_event("completed", "success")

    first = submit_gitea(a["url"], start)
    assert_routed_webhooks(first, start_rule, @gitea_started, dev: dev)

    second = submit_gitea(a["url"], finish)
    assert_routed_webhooks(second, fanout_rule, @gitea_completed, dev: dev, qa: qa)

    # A copied payload from A cannot claim its source at B's URL.
    third = submit_gitea(b["url"], Map.put(start, "source_id", a["id"]))
    refute third == first
    assert_routed_webhooks(third, fanout_rule, @gitea_started, dev: dev, qa: qa)

    unmatched = submit_gitea(b["url"], Map.put(finish, "source_id", a["id"]))
    assert %{success: 1} = drain()
    assert %{"processing" => %{"state" => "no_match"}, "deliveries" => []} = status(unmatched)

    assert %{status: 200, body: %{"receipt_id" => ^second, "duplicate" => true}} =
             gitea_post(a["url"], finish, "workflow_run", "redelivery")

    assert %{success: 0} = drain()
    refute_received {:hook, _, _, _}

    prior_history = history(fanout_rule)
    assert [%{"receipt_id" => ^third}, %{"receipt_id" => ^second}] = prior_history

    assert %{"id" => ^fanout_rule, "inputs" => ^saved, "target_ids" => ^targets} =
             build_conn()
             |> authenticate()
             |> put(@base <> "/rules/" <> fanout_rule, %{
               name: "Renamed rule",
               enabled: true,
               inputs: fanout_inputs,
               target_ids: targets
             })
             |> json_response(200)

    assert history(fanout_rule) == prior_history
    assert listed_inbound_webhooks() == [a, b]

    assert %{"rules" => rules} =
             build_conn() |> authenticate() |> get(@base <> "/rules") |> json_response(200)

    assert %{"name" => "Renamed rule", "inputs" => ^saved, "target_ids" => ^targets} =
             Enum.find(rules, &(&1["id"] == fanout_rule))
  end

  test "invalid source and event inputs and ambiguous legacy edits cannot alter a rule" do
    a = named_inbound_webhook("A")
    dev = register(%{channel: "webhook", name: "Dev", destination_url: receiver(:dev)})
    inputs = [selector(a, @gitea_started)]
    assert %{"id" => id} = scoped_rule(inputs, [dev])
    path = @base <> "/rules/" <> id
    original = %{name: "Scoped", enabled: true, inputs: inputs, target_ids: [dev]}

    for attrs <- [
          %{original | inputs: []},
          %{original | inputs: [selector(%{"id" => Ecto.UUID.generate()}, @gitea_started)]},
          %{original | inputs: [selector(%{"id" => "bad-id"}, @gitea_started)]},
          %{original | inputs: [selector(a, "document.created")]},
          %{original | inputs: [selector(a, "conversation.stage_completed")]},
          %{original | inputs: inputs ++ [%{"source_id" => nil, "type" => @type_name}]},
          %{original | inputs: [selector(a, "unknown")]},
          %{original | inputs: [%{"type" => @gitea_started}]},
          Map.put(original, :events, [@gitea_started]),
          original |> Map.delete(:inputs) |> Map.put(:events, [@gitea_started])
        ] do
      assert %{"error" => %{"code" => "invalid_fields"}} =
               build_conn() |> authenticate() |> put(path, attrs) |> json_response(422)
    end

    assert %{
             "rules" => [
               %{
                 "id" => ^id,
                 "events" => [],
                 "inputs" => [%{"source" => "external/gitea", "type" => @gitea_started}],
                 "target_ids" => [^dev]
               }
             ]
           } =
             build_conn() |> authenticate() |> get(@base <> "/rules") |> json_response(200)
  end

  test "an old global selection cannot receive traffic, even when forcibly enabled", %{
    ingress: url
  } do
    target = register(%{channel: "webhook", name: "Dev", destination_url: receiver(:dev)})
    id = rule([target], [@gitea_started, "document.created"])

    Repo.insert!(%Rule{
      rule_id: id,
      source: "external/gitea",
      type: @gitea_started,
      target_id: target
    })

    Repo.insert!(%Rule{source: "external/gitea", type: @gitea_started, target_id: target})
    toggle(id, false)
    toggle(id, true)

    assert %{
             "rules" => [
               %{
                 "events" => ["document.created"],
                 "retired_inputs" => [%{"source_id" => nil, "type" => @gitea_started}]
               }
             ]
           } =
             build_conn() |> authenticate() |> get(@base <> "/rules") |> json_response(200)

    assert build_conn()
           |> authenticate()
           |> put(@base <> "/rules/" <> id, %{
             name: "old",
             enabled: true,
             events: ["document.created"],
             target_ids: [target]
           })
           |> json_response(422)

    start = gitea_event("in_progress")
    receipt = submit_gitea(url, start)
    assert_routed_webhooks(receipt, id, @gitea_started, dev: target)

    for _ <- 1..2 do
      other = submit_gitea(inbound_url(url, inbound_webhook()), start)
      assert %{success: 1} = drain()
      assert %{"processing" => %{"state" => "no_match"}} = status(other)
    end

    refute_received {:hook, _, _, _}
  end

  test "the native Gitea event header decides whether a valid start body is admitted", %{
    ingress: ingress
  } do
    configure_bots()
    stub_feishu()
    target_id = register(%{channel: "feishu", bot_id: bot("A").id})
    rule([target_id], [@gitea_started])
    url = ingress
    body = gitea_event("in_progress")

    # Check ignored and rejected deliveries before accepting this same run so
    # deduplication cannot mask an unintended notification.
    assert %{status: 204} = gitea_post(url, body, "workflow_job")
    assert_no_gitea_notification()

    assert %{status: 422, body: %{"error" => %{"code" => "invalid_fields"}}} =
             Req.post!(url, json: body, headers: [{"x-gitea-delivery", "fixture-delivery"}])

    assert_no_gitea_notification()

    assert %{status: 204} =
             Req.post!(url,
               json: body,
               headers: [{"x-gitea-event", "workflow_run"}, {"x-gitea-event", "workflow_run"}]
             )

    assert_no_gitea_notification()

    id = submit_gitea(url, body)
    assert Repo.aggregate(RintoPMO.EventBus.Receipt, :count) == 1
    assert_gitea_delivery(id, target_id, @gitea_started, "已开始")
  end

  test "native Gitea lifecycle is routed and receipted once per phase and attempt", %{
    ingress: ingress
  } do
    configure_bots()
    stub_feishu()
    target_id = register(%{channel: "feishu", bot_id: bot("A").id})
    rule_id = rule([target_id], [@gitea_started, @gitea_completed])
    url = ingress

    catalog = build_conn() |> authenticate() |> get(@base <> "/events") |> json_response(200)

    for type <- [@gitea_started, @gitea_completed] do
      assert %{"source" => "external/gitea", "type" => type} in catalog["events"]
    end

    assert_gitea_ignored(url)

    start = gitea_event("in_progress")
    id = submit_gitea(url, start)

    assert %{status: 422} = gitea_post(url, Map.put(start, "source", "multica"), "workflow_run")
    replay = Map.put(start, "source", "other")

    assert %{status: 200, body: %{"duplicate" => true, "receipt_id" => ^id}} =
             gitea_post(url, replay, "workflow_run", "another-delivery")

    assert_gitea_delivery(id, target_id, @gitea_started, "已开始")

    finish = gitea_event("completed", "success")
    done = submit_gitea(url, finish)

    assert %{status: 200, body: %{"duplicate" => true, "receipt_id" => ^done}} =
             gitea_post(url, finish, "workflow_run", "final-redelivery")

    assert %{status: 409, body: %{"error" => %{"code" => "idempotency_conflict"}}} =
             gitea_post(url, gitea_event("completed", "failure"), "workflow_run")

    assert %{success: 2, failure: 0} = drain()
    assert_receive {:patch_card, "om-fake", card}
    assert_gitea_card(card, "成功")
    assert Jason.encode!(card) =~ "耗时 2 分 34 秒"

    assert [%{"target_id" => ^target_id, "state" => "succeeded", "attempts" => 1}] =
             status(done)["deliveries"]

    refute_received {:card, _, _, _}

    # Gitea reuses the run ID for a rerun. No prior start is required for any result.
    for {conclusion, attempt, label} <- [
          {"failure", 2, "失败"},
          {"cancelled", 3, "已取消"},
          {"skipped", 4, "已跳过"}
        ] do
      body =
        put_in(gitea_event("completed", conclusion), ["workflow_run", "run_attempt"], attempt)

      id = submit_gitea(url, body)
      assert_gitea_delivery(id, target_id, @gitea_completed, label)
    end

    assert %{success: 0} = drain()
    refute_received {:card, _, _, _}

    triggers = history(rule_id)
    assert length(triggers) == 5

    assert Enum.frequencies_by(triggers, & &1["type"]) ==
             %{@gitea_started => 1, @gitea_completed => 4}

    assert Enum.all?(triggers, &(&1["source"] == "external/gitea" and &1["state"] == "succeeded"))
  end

  test "malformed supported Gitea actions do not reserve a receipt", %{ingress: ingress} do
    url = inbound_url(ingress, inbound_webhook())

    for payload <- [
          Map.delete(gitea_event("in_progress"), "workflow_run"),
          put_in(gitea_event("in_progress"), ["repository", "full_name"], "../project"),
          put_in(gitea_event("in_progress"), ["workflow_run", "run_attempt"], -1),
          gitea_event("completed", "unknown")
        ] do
      assert %{status: 422, body: %{"error" => %{"code" => "invalid_fields"}}} =
               gitea_post(url, payload, "workflow_run")
    end

    assert %{status: 422, body: %{"error" => %{"code" => "invalid_fields"}}} =
             Req.post!(url, json: %{"action" => "completed", "workflow_job" => %{}})

    assert_no_gitea_notification()
  end

  test "registered webhook and two bot bindings have independent receipts and retries", %{
    ingress: url
  } do
    receiver = receiver()
    configure_bots()
    webhook = register(%{channel: "webhook", name: "Relay", destination_url: receiver})
    bot_a = register(%{channel: "feishu", bot_id: scan_bot("A")})
    bot_b = register(%{channel: "feishu", bot_id: scan_bot("B")})
    stub_feishu()
    first = rule([webhook])
    issue = event("issue")
    receipt = submit(url, issue)
    drain()

    assert_receive {:hook,
                    %{
                      "source" => "external/multica",
                      "payload" => %{"card" => %{"schema" => "2.0"}}
                    }, _}

    assert [%{"target_id" => ^webhook, "state" => "succeeded"}] = status(receipt)["deliveries"]
    refute_received {:card, _, _, _}

    update_rule(first, [webhook, bot_a, bot_b])
    chat = event("chat")
    id = submit(url, chat)
    assert %{failure: 1} = drain()
    assert_receive {:hook, %{"type" => @type_name}, _}
    assert_receive {:card, "A", _, card}
    assert_receive {:card, "B", uuid, ^card}
    assert card == chat["payload"]["card"]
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
    rule([bot_b])
    issue = put_in(issue, ["payload", "card", "header", "title", "content"], "结论已记录")
    receipt = submit(url, %{issue | "event_id" => "another-issue"})
    assert %{success: 3} = drain()
    assert_receive {:card, "A", _, card}
    assert_receive {:card, "B", _, ^card}
    assert card == issue["payload"]["card"]

    assert Enum.sort(Enum.map(status(receipt)["deliveries"], & &1["target_id"])) ==
             Enum.sort([bot_a, bot_b])

    refute_received {:hook, _, _}
  end

  @tag :tmp_dir
  test "a converted bot sends on its original binding and rule without the original key", %{
    ingress: url,
    tmp_dir: dir
  } do
    configure_bots()
    stub_feishu()
    bot = bot("A")
    target_id = register(%{channel: "feishu", bot_id: bot.id})
    rule_id = rule([target_id])
    key = :crypto.strong_rand_bytes(32)
    path = Path.join(dir, "legacy.key")
    File.write!(path, Base.encode64(key))
    File.chmod!(path, 0o600)

    # Build the pre-upgrade fixture with an already-saved rule and a legacy credential.
    assert {:ok, %{bots: 1, registrations: 0}} = CredentialMigration.run(:to_legacy, path)
    assert {:error, :credentials_unavailable} = Bot.credential(Repo.get!(Bot, bot.id))

    assert {:ok, %{bots: 1, registrations: 0}} = CredentialMigration.run(:to_plaintext, path)
    File.rm!(path)
    assert {:ok, %{bots: 0, registrations: 0}} = CredentialMigration.run(:to_plaintext, nil)
    assert Repo.get!(Bot, bot.id) == bot

    receipt = submit(url, event("issue"))
    assert %{success: 2} = drain()
    assert_receive {:card, "A", _, card}
    assert card == event("issue")["payload"]["card"]
    assert [%{"target_id" => ^target_id, "state" => "succeeded"}] = status(receipt)["deliveries"]
    assert [%{"state" => "succeeded"}] = history(rule_id)
  end

  test "two matching rules send to the same binding twice; manual retry preserves the failed delivery",
       %{ingress: url} do
    configure_bots()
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

  test "bot deletion reports distinct enabled and disabled rule references" do
    configure_bots()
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

  test "retirement refuses active bus work, then keeps terminal history without making the bot usable",
       %{ingress: ingress} do
    configure_bots()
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

  test "a queued bot test prevents retirement; its receipt remains after deletion" do
    configure_bots()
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

  @tag :empty_sources
  test "delete requires authentication and removes only unused configuration", %{ingress: ingress} do
    source = named_inbound_webhook("Unused source")
    target = register(%{channel: "webhook", name: "Unused", destination_url: receiver()})
    rule = scoped_rule([selector(source, @gitea_started)], [target])["id"]
    toggle(rule, false)
    rule_path = @base <> "/rules/" <> rule
    source_path = @base <> "/inbound-webhooks/" <> source["id"]
    target_path = @base <> "/targets/" <> target

    assert %{"version_id" => version} =
             build_conn()
             |> authenticate()
             |> put(target_path, %{name: "New version", destination_url: "http://localhost/new"})
             |> json_response(200)

    refute version == target
    assert delete_notification("targets", version, 404)["error"]["code"] == "not_found"

    for path <- [rule_path, source_path, target_path] do
      assert build_conn() |> delete(path) |> json_response(401)
      assert build_conn() |> authenticate() |> delete(path) |> response(204) == ""

      assert %{"error" => %{"code" => "not_found"}} =
               build_conn() |> authenticate() |> delete(path) |> json_response(404)
    end

    refute Repo.get(Target, target)
    refute Repo.get(Target, version)
    assert Repo.aggregate(Rule, :count) == 0
    assert listed_inbound_webhooks() == []

    assert %{status: 404, body: %{"error" => %{"code" => "not_found"}}} =
             gitea_post(
               inbound_url(ingress, source["path"]),
               gitea_event("in_progress"),
               "workflow_run"
             )

    assert_no_gitea_notification()

    assert %{"events" => events} =
             build_conn() |> authenticate() |> get(@base <> "/events") |> json_response(200)

    assert %{"source" => "external/gitea", "type" => @gitea_started} in events
  end

  @tag :empty_sources
  test "disabled named and legacy selectors still protect their source and target" do
    source = named_inbound_webhook("Source")

    target =
      register(%{
        channel: "webhook",
        name: "Target",
        destination_url: "http://localhost/?private=fixture"
      })

    rule_id = scoped_rule([selector(source, @gitea_started)], [target])["id"]
    toggle(rule_id, false)

    Repo.insert!(%Rule{
      source: "external/gitea",
      type: @gitea_started,
      target_id: target,
      enabled: false
    })

    before = Repo.all(from(r in Rule, order_by: r.id))
    assert_blocked("inbound-webhooks", source["id"], %{"rule_selections" => 1, "receipts" => 0})
    assert_blocked("targets", target, %{"rule_selections" => 2, "deliveries" => 0, "tests" => 0})
    assert Repo.all(from(r in Rule, order_by: r.id)) == before

    assert [%{"id" => ^rule_id, "enabled" => false}] =
             (build_conn()
              |> authenticate()
              |> get(@base <> "/rules")
              |> json_response(200))["rules"]

    assert [^source] = listed_inbound_webhooks()
    assert %Target{id: ^target} = Repo.get(Target, target)
  end

  test "a receipt protects its source before and after unmatched routing", %{ingress: ingress} do
    source = named_inbound_webhook("Receipts only")
    url = inbound_url(ingress, source["path"])
    body = gitea_event("in_progress")
    id = submit_gitea(url, body)
    blockers = %{"rule_selections" => 0, "receipts" => 1}
    assert_blocked("inbound-webhooks", source["id"], blockers)
    assert %{success: 1} = drain()
    assert_blocked("inbound-webhooks", source["id"], blockers)
    assert %{"processing" => %{"state" => "no_match"}} = status(id)

    assert %{status: 200, body: %{"receipt_id" => ^id, "duplicate" => true}} =
             gitea_post(url, body, "workflow_run")
  end

  test "pending delivery and historical attempts protect their rule and old target version", %{
    ingress: ingress
  } do
    url = receiver()
    target = register(%{channel: "webhook", name: "Old", destination_url: url <> "/reject"})
    rid = rule([target])
    receipt = submit(ingress, event("issue"))
    assert :ok = ProcessEvent.perform(Repo.get!(Oban.Job, Repo.get!(Receipt, receipt).job_id))
    toggle(rid, false)

    assert [%{"state" => "pending", "version_id" => ^target}] = status(receipt)["deliveries"]
    assert_blocked("rules", rid, %{"deliveries" => 1})
    assert_blocked("targets", target, %{"deliveries" => 1, "rule_selections" => 1, "tests" => 0})
    assert %{success: 1, failure: 0, cancelled: 1} = drain()

    build_conn()
    |> authenticate()
    |> put(@base <> "/targets/" <> target, %{name: "Current", destination_url: url})
    |> json_response(200)

    new_target = register(%{channel: "webhook", name: "Other", destination_url: url})
    update_rule(rid, [new_target])

    assert [%{"deliveries" => [%{"version_id" => ^target, "attempt_log" => [_]}]}] =
             before = history(rid)

    assert_blocked("rules", rid, %{"deliveries" => 1})
    assert_blocked("targets", target, %{"deliveries" => 1, "rule_selections" => 0, "tests" => 0})
    assert history(rid) == before
  end

  test "a saved probe on a superseded target version blocks deletion" do
    url = receiver()
    id = register(%{channel: "webhook", name: "Probe", destination_url: url})
    path = @base <> "/targets/" <> id

    assert %{"succeeded" => true} =
             build_conn() |> authenticate() |> post(path <> "/test") |> json_response(200)

    build_conn()
    |> authenticate()
    |> put(path, %{name: "New", destination_url: url <> "/reject"})
    |> json_response(200)

    assert_blocked("targets", id, %{"deliveries" => 0, "rule_selections" => 0, "tests" => 1})
    assert %Target{current: false, last_test: %{"succeeded" => true}} = Repo.get(Target, id)
  end

  test "removing an unused Feishu target preserves the bot and its independent test job" do
    configure_bots()
    stub_feishu()
    %Bot{id: bot_id} = bot("A")
    target = register(%{channel: "feishu", bot_id: bot_id})

    assert %{"test_id" => test_id} =
             build_conn()
             |> authenticate()
             |> post(bot_path(bot_id) <> "/test", %{binding_version: 1})
             |> json_response(202)

    bot = Repo.get!(Bot, bot_id)
    assert delete_notification("targets", target, 204) == ""
    assert Repo.get(Bot, bot_id) == bot
    assert %{success: 1} = Oban.drain_queue(queue: :notify)
    assert_receive {:card, "A", ^test_id, _}

    assert %{"status" => "sent"} =
             build_conn() |> get("/notify/" <> test_id) |> json_response(200)

    refute register(%{channel: "feishu", bot_id: bot_id}) == target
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

  test "document creation and selected formal publication produce events", %{
    current_actor: actor
  } do
    stub_with(RintoPMO.ActorsMock, RintoPMO.Actors)
    stub_with(RintoPMO.AnnotationsMock, RintoPMO.Annotations)
    configure_bots()
    stub_feishu()
    hook = register(%{channel: "webhook", name: "Relay", destination_url: receiver()})
    bot = register(%{channel: "feishu", bot_id: bot("A").id})
    rule([hook, bot], ["document.created", "document.published"])
    req = insert(:requirement)
    attrs = %{title: "Draft", actor_id: actor.id, kind: :general, requirement_id: req.id}
    {:ok, empty} = Documents.create_document(attrs)
    {:ok, doc} = Documents.create_document(Map.put(attrs, :markdown, "## One\n\nText"))
    drain()

    for document <- [empty, doc] do
      id = document.id

      assert_receive {:hook,
                      %{"type" => "document.created", "payload" => %{"document_id" => ^id}}, _}
    end

    created =
      for _ <- 1..2 do
        assert_receive {:card, "A", _, card}
        card_text(card, "文档已创建")
      end

    assert Enum.sort(created) == Enum.sort([doc.id, empty.id])

    refute_received {:hook, _, _}
    base = doc.latest_revision.id
    assert {:ok, formal} = Documents.formalize_document(doc)

    assert {:ok, %{outcome: :working_copy_saved}} =
             Documents.update_content(formal, insert(:multica_agent), %{
               "base_revision_id" => base,
               "title" => "Published"
             })

    assert {:ok, %{proposals: [%{"id" => id}]}} = WorkingCopies.review(formal)

    attrs = %{base_revision_id: base, actor_id: actor.id, proposal_ids: [id]}
    assert {:ok, %{current_revision_id: revision}} = Documents.commit_proposals(formal, attrs)
    assert {:error, :stale_document, _} = Documents.commit_proposals(formal, attrs)
    drain()

    assert_receive {:hook,
                    %{
                      "type" => "document.published",
                      "payload" => %{"revision_id" => ^revision, "result" => "published"}
                    }, _}

    assert_receive {:card, "A", _, card}
    assert card_text(card, "文档发布操作完成") == "#{doc.id} · published"
    refute_received {:hook, _, _}
  end

  defp delete_notification(collection, id, status) do
    conn = build_conn() |> authenticate() |> delete(@base <> "/#{collection}/#{id}")
    if status == 204, do: response(conn, 204), else: json_response(conn, status)
  end

  defp assert_blocked(collection, id, blockers) do
    assert %{
             "error" => %{
               "code" => "notification_in_use",
               "details" => %{"blockers" => ^blockers} = details
             }
           } =
             delete_notification(collection, id, 409)

    assert details == %{"blockers" => blockers}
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
             inputs: inputs_for([@type_name]),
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

  defp event(kind), do: %{agent_event("cleanup") | "event_id" => kind}

  defp inputs_for(types) do
    for type <- types do
      id =
        if type in [@type_name, @gitea_started, @gitea_completed],
          do: Repo.get_by!(RintoPMO.EventBus.InboundWebhook, name: "Default").id

      %{source_id: id, type: type}
    end
  end

  defp inbound_webhook do
    assert %{"id" => id, "path" => path} =
             build_conn()
             |> authenticate()
             |> post(@base <> "/inbound-webhooks", %{name: "CI"})
             |> json_response(201)

    assert path == "/webhooks/#{id}"
    path
  end

  defp configure_ingress_origin(ingress) do
    origin = ingress |> URI.parse() |> Map.put(:path, nil) |> URI.to_string()
    key = :inbound_webhook_origin
    app = :rinto_pmo_web
    previous = Application.fetch_env(app, key)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(app, key, value)
        :error -> Application.delete_env(app, key)
      end
    end)

    Application.put_env(app, key, origin)
    origin
  end

  defp named_inbound_webhook(name) do
    conn =
      build_conn()
      |> authenticate()
      |> post(@base <> "/inbound-webhooks", %{name: name})

    assert get_resp_header(conn, "cache-control") == ["no-store"]
    json_response(conn, 201)
  end

  defp listed_inbound_webhooks do
    conn = build_conn() |> authenticate() |> get(@base <> "/inbound-webhooks")
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert %{"inbound_webhooks" => sources} = json_response(conn, 200)
    sources
  end

  defp selector(webhook, type), do: %{"source_id" => webhook["id"], "type" => type}

  defp scoped_rule(inputs, ids) do
    build_conn()
    |> authenticate()
    |> post(@base <> "/rules", %{name: "Scoped", enabled: true, inputs: inputs, target_ids: ids})
    |> json_response(201)
  end

  defp assert_routed_webhooks(receipt_id, rule_id, type, destinations) do
    assert %{success: count, failure: 0} = drain()
    assert count == 1 + length(destinations)

    assert %{"processing" => %{"state" => "matched"}, "deliveries" => deliveries} =
             status(receipt_id)

    assert length(deliveries) == length(destinations)

    for {receiver, target_id} <- destinations do
      assert %{"delivery_id" => delivery_id, "rule_id" => ^rule_id, "state" => "succeeded"} =
               Enum.find(deliveries, &(&1["target_id"] == target_id))

      assert_receive {:hook, ^receiver, %{"type" => ^type} = envelope, [^delivery_id]}
      assert Enum.sort(Map.keys(envelope)) == ~w(event_id payload source type)

      if type in [@gitea_started, @gitea_completed] do
        assert Enum.sort(Map.keys(envelope["payload"])) ==
                 ~w(repository run_attempt run_id status workflow)
      end
    end

    refute_received {:hook, _, _, _}
  end

  defp inbound_url(legacy_url, path), do: URI.merge(legacy_url, path) |> to_string()

  defp gitea_event(action, conclusion \\ nil) do
    event = @gitea_fixture |> File.read!() |> Jason.decode!()
    event = put_in(event["action"], action)
    run_status = if action == "requested", do: "queued", else: action
    event = put_in(event["workflow_run"]["status"], run_status)

    if conclusion, do: put_in(event["workflow_run"]["conclusion"], conclusion), else: event
  end

  defp gitea_post(url, body, event, delivery \\ "fixture-delivery") do
    Req.post!(url,
      json: body,
      headers: [{"x-gitea-event", event}, {"x-gitea-delivery", delivery}]
    )
  end

  defp assert_gitea_ignored(url) do
    for action <- ~w(requested queued waiting) do
      assert %{status: 204} = gitea_post(url, gitea_event(action), "workflow_run")
    end

    for event <- ~w(workflow_job workflow_step push) do
      assert %{status: 204} = gitea_post(url, %{"action" => "in_progress", event => %{}}, event)
    end

    assert_no_gitea_notification()
  end

  defp assert_no_gitea_notification do
    assert %{success: 0, failure: 0, cancelled: 0} = drain()
    refute_received {:card, _, _, _}
    assert Repo.aggregate(RintoPMO.EventBus.Receipt, :count) == 0
  end

  defp assert_gitea_delivery(id, target_id, type, label) do
    assert %{success: 2} = drain()
    assert_receive {:card, "A", delivery_id, card}

    assert_gitea_card(card, label)

    assert %{
             "processing" => %{"state" => "matched"},
             "deliveries" => [
               %{"delivery_id" => ^delivery_id, "target_id" => ^target_id, "state" => "succeeded"}
             ]
           } = status(id)

    assert Repo.get!(RintoPMO.EventBus.Receipt, id).type == type
  end

  defp assert_gitea_card(card, label) do
    assert %{
             "config" => %{"update_multi" => true},
             "header" => %{"title" => %{"tag" => "plain_text", "content" => header}},
             "elements" => [
               %{"text" => %{"content" => "Example commit title (not the workflow name)"}},
               %{"text" => %{"content" => "工作流：CI"}},
               %{"columns" => [%{"elements" => rows}]},
               %{"tag" => "action", "actions" => [%{"tag" => "button"}, %{"tag" => "button"}]}
             ]
           } = card

    assert String.ends_with?(header, " " <> label)
    assert Enum.any?(rows, &match?(%{"tag" => "markdown", "content" => "仓库：" <> _}, &1))
    assert Enum.any?(rows, &match?(%{"tag" => "markdown", "content" => "运行：" <> _}, &1))
  end

  test "resource exploration can notify Feishu without changing the webhook event", %{conn: conn} do
    configure_bots()
    stub_feishu()

    bot_target = register(%{channel: "feishu", bot_id: bot("exploration-bot").id})

    hook_target =
      register(%{channel: "webhook", name: "Exploration", destination_url: receiver()})

    events = ~w(fact.resource_exploration_requested habit.resource_exploration_requested)
    rule([bot_target, hook_target], events)

    actor = insert(:multica_agent)
    audit = %{actor_id: actor.id, channel: "mcp"}

    for {kind, label, domain} <- [{"fact", "事实", Facts}, {"habit", "习惯", Habits}] do
      {:ok, record} =
        LegacyKnowledgeFixture.register(
          domain,
          %{subject: "Private subject", statement: "Private text", request_id: "registration"},
          audit
        )

      id = Map.fetch!(record, "#{kind}_id")
      path = "/api/v1/#{kind}s/#{id}/exploration-requests"
      guidance = "仅供执行者的指导。"
      attrs = %{target_actor_id: actor.id, guidance: guidance, request_id: "submit"}

      assert %{"receipt_id" => receipt_id, "status" => "submitted"} =
               conn |> post(path, attrs) |> json_response(200)

      assert %{"receipt_id" => ^receipt_id} = conn |> post(path, attrs) |> json_response(200)

      payload = %{"resource_id" => id, "target_actor_id" => actor.id, "guidance" => guidance}
      type = "#{kind}.resource_exploration_requested"
      outcomes = %{hook_target => "succeeded", bot_target => "succeeded"}
      assert_exploration_notices(receipt_id, type, payload, "#{label} · #{id}", outcomes)
    end
  end

  defp assert_exploration_notices(receipt_id, type, payload, text, outcomes) do
    receipt = Repo.get!(Receipt, receipt_id)
    assert :ok = ProcessEvent.perform(Repo.get!(Oban.Job, receipt.job_id))

    for %{"delivery_id" => id} <- status(receipt_id)["deliveries"] do
      delivery = Repo.get!(Delivery, id)
      job = Repo.get!(Oban.Job, delivery.job_id)
      assert :ok = Deliver.perform(%{job | attempt: 1})
    end

    assert_receive {:hook, envelope, _}

    assert envelope == %{
             "event_id" => receipt.event_id,
             "source" => "pmo",
             "type" => type,
             "payload" => payload
           }

    assert_receive {:card, "exploration-bot", _, card}
    assert card_text(card, "探索请求已提交") == text
    refute_received {:card, _, _, _}
    refute_received {:hook, _, _}

    assert Map.new(status(receipt_id)["deliveries"], &{&1["target_id"], &1["state"]}) == outcomes
    assert Repo.aggregate(from(r in Receipt, where: r.type == ^type), :count) == 1
  end

  test "requirement changes are discoverable and delivered only to subscribed webhooks", %{
    conn: conn,
    current_actor: actor
  } do
    types = ~w(requirement.created requirement.updated requirement.archived)
    events = conn |> get(@base <> "/events") |> json_response(200) |> Map.fetch!("events")
    assert Enum.all?(types, &(%{"source" => "pmo", "type" => &1} in events))

    configure_bots()
    stub_feishu()
    hook = register(%{channel: "webhook", name: "Requirements", destination_url: receiver()})
    bot = register(%{channel: "feishu", bot_id: bot("A").id})

    assert conn
           |> post(@base <> "/rules", %{
             name: "Unsupported",
             enabled: true,
             events: types,
             target_ids: [bot]
           })
           |> response(422)

    rule([hook], types)

    assert {:ok, %{id: id} = requirement} =
             RintoPMO.Factory.create_requirement_fixture(%{title: "Draft"})

    assert {:ok, _} = RintoPMO.Factory.update_requirement(requirement, %{title: "Edited"})

    assert {:ok, _} =
             Requirements.Lifecycle.transition(id, actor, :rest, %{
               "command_id" => Ecto.UUID.generate(),
               "expected_sequence" => 1,
               "to_status" => "cancelled"
             })

    assert {:ok, _} = Requirements.archive_requirement(requirement)
    drain()

    for type <- types do
      assert_receive {:hook,
                      %{
                        "source" => "pmo",
                        "type" => ^type,
                        "payload" => %{"requirement_id" => ^id}
                      }, _key}
    end

    refute_received {:hook, _, _}
    refute_received {:card, _, _, _}
  end

  test "requirement webhook retries the same committed event and hierarchy snapshot", %{
    conn: conn
  } do
    attempt = :atomics.new(1, [])

    target =
      register(%{
        channel: "webhook",
        name: "Requirements",
        destination_url:
          receiver(:requirement, fn ->
            if :atomics.add_get(attempt, 1, 1) == 1, do: 503, else: 204
          end)
      })

    rule([target], ["requirement.status_changed"])

    {:ok, root} = RintoPMO.Factory.create_requirement_fixture(%{title: "Root"})
    assert [%Receipt{type: "requirement.created"}] = Repo.all(Receipt)

    command = %{command_id: Ecto.UUID.generate(), expected_sequence: 1, to_status: "in_design"}
    path = "/api/v1/requirements/#{root.id}/transitions"
    event = conn |> post(path, command) |> json_response(200) |> Map.fetch!("data")
    assert conn |> post(path, command) |> json_response(200) |> Map.fetch!("data") == event

    {:ok, _child} =
      RintoPMO.Factory.create_requirement_fixture(%{title: "Child", parent_id: root.id})

    receipt = Repo.get_by!(Receipt, type: "requirement.status_changed")
    assert :ok = ProcessEvent.perform(Repo.get!(Oban.Job, receipt.job_id))
    delivery = Repo.one!(Delivery)
    job = Repo.get!(Oban.Job, delivery.job_id)
    assert {:error, :temporary} = Deliver.perform(%{job | attempt: 1})
    assert_receive {:hook, :requirement, first, key}

    assert :ok = Deliver.perform(%{job | attempt: 2})
    assert_receive {:hook, :requirement, ^first, ^key}

    assert first == %{
             "source" => "pmo",
             "type" => "requirement.status_changed",
             "event_id" => event["id"],
             "payload" => %{
               "requirement_id" => root.id,
               "parent_id" => nil,
               "is_leaf" => true,
               "from_status" => "backlog",
               "reported_minutes" => nil,
               "to_status" => "in_design",
               "sequence" => event["sequence"],
               "occurred_at" => event["occurred_at"]
             }
           }

    assert Repo.get!(Delivery, delivery.id).outcome == "succeeded"
  end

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
    |> post(@base <> "/rules", %{
      name: "Rule",
      enabled: true,
      inputs: inputs_for(events),
      target_ids: ids
    })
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
        inputs: inputs_for([@type_name]),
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

  defp submit(url, body), do: accepted_receipt(Req.post!(url, json: body))
  defp submit_gitea(url, body), do: accepted_receipt(gitea_post(url, body, "workflow_run"))

  defp accepted_receipt(response) do
    assert %{status: 202, body: %{"receipt_id" => id, "duplicate" => false}} = response
    id
  end

  defp drain, do: Oban.drain_queue(queue: :default, with_recursion: true)

  defp receiver(label \\ nil, response \\ fn -> 204 end) do
    parent = self()

    plug = fn conn, _ ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      envelope = Jason.decode!(body)
      key = Plug.Conn.get_req_header(conn, "idempotency-key")
      send(parent, if(label, do: {:hook, label, envelope, key}, else: {:hook, envelope, key}))

      Plug.Conn.send_resp(
        conn,
        if(conn.request_path == "/recv/reject", do: 400, else: response.()),
        ""
      )
    end

    pid =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit, ip: {127, 0, 0, 1}, port: 0, plug: plug, startup_log: false},
          id: label || :receiver
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}/recv"
  end

  defp configure_bots do
    old = Application.get_env(:rinto_pmo, Notify, [])
    Application.put_env(:rinto_pmo, Notify, req_options: [plug: {Req.Test, __MODULE__}])
    on_exit(fn -> Application.put_env(:rinto_pmo, Notify, old) end)
    Req.Test.set_req_test_to_shared()
  end

  defp bot(name) do
    Repo.insert!(%Bot{
      name: name,
      app_id: name,
      secret: "fixture",
      secret_plaintext: true,
      open_id: name,
      brand: "feishu",
      state: "ready",
      binding_version: 1
    })
  end

  defp scan_bot(name) do
    Req.Test.stub(__MODULE__, fn conn -> scan_request(conn, name) end)

    response =
      build_conn()
      |> authenticate()
      |> post("/api/v1/notify/registrations", %{name: name})

    assert %{"id" => session_id, "state" => "pending"} = json_response(response, 201)
    refute response.resp_body =~ "device-#{name}"

    Repo.get!(Registration, session_id)
    |> Ecto.Changeset.change(poll_after: DateTime.add(Notify.now(), -1))
    |> Repo.update!()

    log_level = Logger.level()

    log =
      try do
        Logger.configure(level: :debug)

        capture_log(fn ->
          assert %{success: 1} = Oban.drain_queue(queue: :default, with_scheduled: true)
          assert %{success: 1} = Oban.drain_queue(queue: :notify, with_recursion: true)
        end)
      after
        Logger.configure(level: log_level)
      end

    refute log =~ "secret-#{name}"
    refute log =~ "device-#{name}"

    assert {:ok, %Registration{bot_id: bot_id, device_code: nil}} =
             Onboarding.registration(session_id)

    response = build_conn() |> authenticate() |> get(bot_path(bot_id))
    assert %{"state" => "ready", "binding_version" => 1} = json_response(response, 200)
    refute response.resp_body =~ "secret-#{name}"
    refute Map.has_key?(json_response(response, 200), "secret")
    bot_id
  end

  defp scan_request(%{request_path: "/oauth/v1/app/registration"} = conn, name) do
    {:ok, form, conn} = Plug.Conn.read_body(conn)

    case URI.decode_query(form) do
      %{"action" => "begin"} ->
        Req.Test.json(conn, %{
          device_code: "device-#{name}",
          verification_uri_complete: "https://accounts.feishu.cn/page/launcher?user_code=fake",
          interval: 5,
          expires_in: 3600
        })

      %{"action" => "poll", "device_code" => code} ->
        assert code == "device-#{name}"

        Req.Test.json(conn, %{
          client_id: name,
          client_secret: "secret-#{name}",
          user_info: %{open_id: name, tenant_brand: "feishu", tenant_key: "tenant-#{name}"}
        })
    end
  end

  defp scan_request(
         %{request_path: "/open-apis/auth/v3/tenant_access_token/internal"} = conn,
         name
       ) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    assert %{"app_id" => ^name, "app_secret" => secret} = Jason.decode!(body)
    assert secret == "secret-#{name}"
    Req.Test.json(conn, %{code: 0, tenant_access_token: "binding-#{name}", expire: 3600})
  end

  defp scan_request(%{request_path: "/open-apis/im/v1/messages"} = conn, name) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    assert %{"receive_id" => ^name} = Jason.decode!(body)
    assert get_req_header(conn, "authorization") == ["Bearer binding-#{name}"]
    Req.Test.json(conn, %{code: 0, data: %{message_id: "om-test"}})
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

          %{"uuid" => uuid, "receive_id" => bot, "content" => card, "msg_type" => "interactive"} =
            Jason.decode!(body)

          send(parent, {:card, bot, uuid, Jason.decode!(card)})

          message_result(conn, bot, counter, failure)

        "/open-apis/im/v1/messages/" <> message_id ->
          assert conn.method == "PATCH"
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert %{"content" => content} = body = Jason.decode!(body)
          assert map_size(body) == 1
          send(parent, {:patch_card, message_id, Jason.decode!(content)})

          Req.Test.json(conn, %{code: 0, data: %{}})
      end
    end)
  end

  defp message_result(conn, _bot, _counter, {:always, :timeout}),
    do: Req.Test.transport_error(conn, :timeout)

  defp message_result(conn, _bot, _counter, {:always, status}) do
    conn
    |> put_status(status)
    |> Req.Test.json(if(status == 400, do: %{code: 230_025}, else: %{}))
  end

  defp message_result(conn, bot, counter, failure) do
    if bot == "B" and Agent.get_and_update(counter, &{&1, &1 + 1}) == 0,
      do: conn |> put_status(failure) |> Req.Test.json(%{}),
      else: Req.Test.json(conn, %{code: 0, data: %{message_id: "om-fake"}})
  end

  defp card_text(card, title) do
    assert %{
             "header" => %{"title" => %{"tag" => "plain_text", "content" => ^title}},
             "elements" => [
               %{"tag" => "div", "text" => %{"tag" => "plain_text", "content" => body}}
             ]
           } = card

    body
  end
end
