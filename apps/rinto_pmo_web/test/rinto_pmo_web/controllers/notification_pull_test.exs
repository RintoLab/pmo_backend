defmodule RintoPMOWeb.NotificationPullTest do
  use RintoPMOWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias RintoPMO.{Actors, EventBus, Repo}
  alias RintoPMO.EventBus.{InboundWebhooks, Routing, Targets}

  @root "/api/v1/notifications"
  @pull @root <> "/pull"
  @requirements ~w(requirement.created requirement.updated requirement.archived requirement.status_changed)

  test "standard target DTO, name constraints and blockers for persistent targets" do
    attrs = %{"channel" => "persistent", "name" => " Ops "}

    assert %{
             "id" => id,
             "version_id" => id,
             "name" => "Ops",
             "channel" => "persistent",
             "enabled" => true,
             "ready" => true,
             "host" => nil,
             "last_test" => nil,
             "bot_id" => nil,
             "binding_version" => nil
           } = created = management_post("/targets", attrs) |> json_response(201)

    refute Map.has_key?(created, "rule_count")

    assert %{"error" => %{"code" => "channel_name_taken"}} =
             management_post("/targets", %{attrs | "name" => "Ops"}) |> json_response(409)

    assert %{"name" => "ops"} =
             management_post("/targets", %{attrs | "name" => "ops"}) |> json_response(201)

    for name <- ["", "  ", "a\0", String.duplicate("界", 85) <> " ", 123] do
      assert %{"error" => %{"code" => "invalid_fields"}} =
               management_post("/targets", %{attrs | "name" => name}) |> json_response(422)
    end

    assert %{"name" => name} =
             management_post("/targets", %{attrs | "name" => String.duplicate("界", 85)})
             |> json_response(201)

    assert byte_size(name) == 255
    assert management_post("/targets", Map.put(attrs, "bot_id", id)).status == 422
    assert management_post("/targets/" <> id <> "/test", %{}).status == 404

    assert (build_conn()
            |> authenticate()
            |> put(@root <> "/targets/" <> id, %{name: "new"})).status == 404

    assert {:ok, %{id: rule}} = Routing.create(rule_attrs([id], @requirements, false))

    assert %{"targets" => rows} =
             build_conn() |> authenticate() |> get(@root <> "/targets") |> json_response(200)

    assert %{"rule_count" => 1, "ready" => true} = Enum.find(rows, &(&1["id"] == id))

    assert %{
             "error" => %{
               "code" => "notification_in_use",
               "details" => %{"blockers" => %{"rule_selections" => 4}}
             }
           } =
             build_conn()
             |> authenticate()
             |> delete(@root <> "/targets/" <> id)
             |> json_response(409)

    assert {:ok, :deleted} = Routing.delete(rule)
    assert (build_conn() |> authenticate() |> delete(@root <> "/targets/" <> id)).status == 204
    assert %{"id" => new_id} = management_post("/targets", attrs) |> json_response(201)
    assert new_id != id
    assert_pull(%{mode: "read", channel_id: id}, 404, "not_found")
  end

  test "pull accepts only body selectors, never mutates on validation errors, and uses bigints as strings" do
    target = target("Channel")
    receipt = emit_document(target, "pull-one")
    unknown = Ecto.UUID.generate()
    ordinary = Repo.insert!(%EventBus.Target{channel: "webhook", name: "not-a-channel"}).id

    for fields <- [
          %{},
          %{mode: "unread"},
          %{mode: "unknown", channel_id: target},
          %{mode: "unread", channel_id: target, channel_name: "Channel"},
          %{mode: "unread", channel_id: "bad"},
          %{mode: "unread", channel_id: target, limit: 1.0},
          %{mode: "unread", channel_id: target, limit: 101},
          %{mode: "unread", channel_id: target, after_seq: "0"},
          %{mode: "read", channel_id: target, after_seq: 0},
          %{mode: "read", channel_id: target, after_seq: "9223372036854775808"},
          %{mode: "read", channel_id: target, after_seq: "1e2"},
          %{mode: "read", channel_id: target, after_seq: "-1"},
          %{mode: "unread", channel_id: target, _method: "DELETE"}
        ] do
      assert_pull(fields, 422, "invalid_fields")
    end

    assert_pull(%{mode: "unread", channel_id: unknown}, 404, "not_found")
    assert_pull(%{mode: "unread", channel_id: ordinary}, 404, "not_found")
    assert_pull(%{mode: "unread", channel_name: "channel"}, 404, "not_found")

    assert %{status: 422} = pull(%{}, "?mode=unread&channel_id=" <> target)

    for body <- ["[]", "null", ~s({"channel_name":"Channel","mode":"read","mode":"unread"})] do
      assert %{status: 422} = raw_pull(authenticate(build_conn()), body)
    end

    assert %{status: 422} =
             build_conn() |> authenticate() |> post(@pull, %{mode: "unread", channel_id: target})

    assert %{status: 401} = raw_pull(build_conn(), "{}", "?token=" <> Actors.configured_token())

    assert %{status: 401} =
             raw_pull(
               put_req_header(build_conn(), "authorization", "Bearer synthetic-wrong"),
               "{}"
             )

    assert %{"channel_id" => ^target, "messages" => []} =
             pull(%{mode: "read", channel_id: target}) |> json_response(200)

    assert %{
             "channel_name" => "Channel",
             "messages" => [%{"seq" => "1", "delivery_id" => delivery, "read_at" => time}]
           } =
             pull(%{mode: "unread", channel_name: " Channel "}) |> json_response(200)

    assert {:ok, _, 0} = DateTime.from_iso8601(time)

    assert %{
             "deliveries" => [
               %{"delivery_id" => ^delivery, "channel" => "persistent", "state" => "succeeded"}
             ]
           } =
             build_conn()
             |> authenticate()
             |> get(@root <> "/receipts/" <> receipt)
             |> json_response(200)

    for cursor <- ["000000000000000000000000000", "9223372036854775807"] do
      expected = if String.starts_with?(cursor, "0"), do: [delivery], else: []
      report = pull(%{mode: "read", channel_id: target, after_seq: cursor}) |> json_response(200)
      assert Enum.map(report["messages"], & &1["delivery_id"]) == expected
    end
  end

  test "an HTTP client can discard the successful unread response and recover through read pages without logs" do
    server =
      start_supervised!(
        {Bandit, ip: {127, 0, 0, 1}, port: 0, startup_log: false, plug: @endpoint}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    target = target("Ops")
    marker = "private-payload-" <> Ecto.UUID.generate()
    receipt = emit_document(target, marker)
    {:ok, %{deliveries: [%{delivery_id: delivery}]}} = EventBus.lookup(receipt)
    query_marker = "private-query-" <> Ecto.UUID.generate()
    supplied = "private-invalid-bearer-" <> Ecto.UUID.generate()
    url = "http://127.0.0.1:#{port}#{@pull}?ignored=#{query_marker}"
    auth = [{"authorization", "Bearer " <> Actors.configured_token()}]
    before_level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: before_level) end)

    log =
      capture_log(fn ->
        assert %{status: 200, headers: %{"cache-control" => ["no-store"]}} =
                 Req.post!(url, headers: auth, json: %{mode: "unread", channel_name: "Ops"})

        # The caller ignores the first response completely. Recovery needs no response ID.
        assert %{status: 200, body: %{"messages" => [message]}} =
                 Req.post!(url,
                   headers: auth,
                   json: %{mode: "read", channel_id: target, after_seq: "0", limit: 1}
                 )

        assert %{"delivery_id" => ^delivery, "seq" => "1", "payload" => %{"marker" => ^marker}} =
                 message

        assert %{status: 200, body: %{"messages" => [^message]}} =
                 Req.post!(url, headers: auth, json: %{mode: "read", channel_id: target})

        assert %{status: 200, body: %{"messages" => []}} =
                 Req.post!(url,
                   headers: auth,
                   json: %{mode: "read", channel_id: target, after_seq: "1"}
                 )

        assert %{status: 401, headers: %{"cache-control" => ["no-store"]}} =
                 Req.post!(url, headers: [{"authorization", "Bearer " <> supplied}], json: %{})

        assert %{
                 status: 400,
                 headers: %{"cache-control" => ["no-store"]},
                 body: %{"error" => %{"code" => "invalid_json"}}
               } =
                 Req.post!(url,
                   headers: [{"content-type", "application/json"} | auth],
                   body: ~s({"#{marker}":)
                 )
      end)

    for private <- [marker, query_marker, supplied, Actors.configured_token()],
        do: refute(log =~ private)
  end

  test "a database lock error while marking projects 503 without exposing SQL error details" do
    target = target("Unavailable")
    emit_document(target, "rollback")

    Repo.query!("""
    CREATE FUNCTION pg_temp.reject_notification_mark() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'nonpublic store diagnosis' USING ERRCODE = '55P03';
    END; $$
    """)

    Repo.query!("""
    CREATE TRIGGER reject_notification_mark
    BEFORE UPDATE ON bus_channel_messages FOR EACH ROW
    EXECUTE FUNCTION pg_temp.reject_notification_mark()
    """)

    conn = pull(%{mode: "unread", channel_id: target})
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert %{"error" => %{"code" => "queue_unavailable"}} = json_response(conn, 503)
    refute conn.resp_body =~ "nonpublic store diagnosis"
  end

  test "all four requirement events reach persistent and webhook routes and reject mixing Feishu" do
    persistent = target("Requirements")

    webhook =
      Repo.insert!(%EventBus.Target{channel: "webhook", name: "Hook", destination: <<1>>}).id

    bot = Repo.insert!(%EventBus.Target{channel: "feishu", name: "Bot"}).id

    assert {:error, :invalid_fields} =
             Routing.create(rule_attrs([persistent, bot], @requirements))

    assert {:ok, %{id: first}} =
             Routing.create(rule_attrs([persistent, persistent], @requirements))

    assert {:ok, %{id: mixed}} = Routing.create(rule_attrs([webhook, persistent], @requirements))

    assert {:error, :invalid_fields} =
             Routing.update(mixed, rule_attrs([persistent, bot], @requirements))

    assert {:ok, _} = Routing.toggle(mixed, %{"enabled" => false})
    assert {:ok, _} = Routing.toggle(mixed, %{"enabled" => true})

    for type <- @requirements do
      key = Ecto.UUID.generate()
      assert {:ok, :ok} = Repo.transact(fn -> {:ok, emit_requirement(type, key)} end)
    end

    # Process real routing jobs; do not invoke external webhooks in this test.
    for job <- Repo.all(Oban.Job), do: assert(EventBus.ProcessEvent.perform(job) == :ok)

    for type <- @requirements do
      receipt = Repo.get_by!(EventBus.Receipt, type: type)
      assert {:ok, %{deliveries: deliveries}} = EventBus.lookup(receipt.id)
      assert Enum.sort(Enum.map(deliveries, & &1.channel)) == ~w(persistent persistent webhook)
      assert Enum.count(deliveries, &(&1.rule_id == first)) == 1

      for %{channel: "persistent", delivery_id: id} <- deliveries do
        job = Repo.get!(Oban.Job, Repo.get!(EventBus.Delivery, id).job_id)
        assert :ok = EventBus.Deliver.perform(%{job | attempt: 1})
      end
    end

    assert %{"messages" => messages} =
             pull(%{mode: "unread", channel_id: persistent}) |> json_response(200)

    assert Enum.frequencies_by(messages, & &1["type"]) == Map.new(@requirements, &{&1, 2})
    assert length(Enum.uniq_by(messages, & &1["delivery_id"])) == 8
  end

  test "inbound source and address scope are unchanged and only the outbound envelope is exposed" do
    id = target("Inbound")
    assert {:ok, a} = InboundWebhooks.create(%{"name" => "A"})
    assert {:ok, b} = InboundWebhooks.create(%{"name" => "B"})
    agent = "agent.notification"
    gitea = "gitea.workflow_run.started"

    assert {:ok, _} =
             Routing.create(%{
               "name" => "Inbound",
               "enabled" => true,
               "target_ids" => [id],
               "inputs" => Enum.map([agent, gitea], &%{"source_id" => a.id, "type" => &1})
             })

    for {address, source, type} <- [
          {a.id, "external/multica", agent},
          {a.id, "external/gitea", gitea},
          {b.id, "external/multica", agent},
          {a.id, "external/gitea", "gitea.workflow_run.completed"}
        ] do
      receipt =
        Repo.insert!(%EventBus.Receipt{
          source: source,
          type: type,
          event_id: Ecto.UUID.generate(),
          inbound_webhook_id: address,
          accepted_at: DateTime.utc_now(),
          digest: <<1>>,
          payload: %{"public" => type},
          card_context: %{"private" => "must not escape"},
          card_version: 3
        })

      job = %Oban.Job{args: %{"receipt_id" => receipt.id}}
      assert :ok = EventBus.ProcessEvent.perform(job)
    end

    assert %{success: 2} = Oban.drain_queue(queue: :default)

    assert %{"messages" => messages} =
             pull(%{mode: "unread", channel_id: id}) |> json_response(200)

    assert Enum.sort(Enum.map(messages, &{&1["source"], &1["type"], &1["payload"]})) ==
             [
               {"external/gitea", gitea, %{"public" => gitea}},
               {"external/multica", agent, %{"public" => agent}}
             ]
  end

  defp emit_requirement("requirement.status_changed", id),
    do: EventBus.record_requirement_status(id, %{"requirement_id" => id})

  defp emit_requirement(type, id),
    do: EventBus.record_requirement_change(type, %{"requirement_id" => id})

  defp emit_document(target, marker) do
    assert {:ok, _} = Routing.create(rule_attrs([target], ["document.created"]))
    id = Ecto.UUID.generate()

    assert {:ok, :ok} =
             Repo.transact(fn ->
               {:ok,
                EventBus.record_document("document.created", %{
                  "document_id" => id,
                  "marker" => marker
                })}
             end)

    assert %{success: 2} = Oban.drain_queue(queue: :default, with_recursion: true)
    Repo.get_by!(EventBus.Receipt, type: "document.created").id
  end

  defp rule_attrs(ids, events, enabled \\ true),
    do: %{"name" => "Route", "target_ids" => ids, "events" => events, "enabled" => enabled}

  defp target(name) do
    assert {:ok, %{id: id}} = Targets.register(%{"channel" => "persistent", "name" => name})
    id
  end

  defp management_post(suffix, attrs),
    do: build_conn() |> authenticate() |> post(@root <> suffix, attrs)

  defp pull(attrs, query \\ ""),
    do: raw_pull(authenticate(build_conn()), Jason.encode!(attrs), query)

  defp raw_pull(conn, body, query \\ "") do
    conn |> put_req_header("content-type", "application/json") |> post(@pull <> query, body)
  end

  defp assert_pull(attrs, status, code) do
    conn = pull(attrs)
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert %{"error" => %{"code" => ^code}} = json_response(conn, status)
  end
end
