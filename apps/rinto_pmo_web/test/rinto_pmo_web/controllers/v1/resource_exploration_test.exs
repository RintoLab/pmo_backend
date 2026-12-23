defmodule RintoPMOWeb.V1.ResourceExplorationTest do
  use RintoPMOWeb.ConnCase, async: false

  import Ecto.Query

  alias RintoPMO.EventBus.{Deliver, Delivery, Instance, ProcessEvent, Receipt, Routing, Targets}
  alias RintoPMO.Knowledge.{FactExploration, Facts, Habits}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Repo

  @default_guidance "请通过 PMO MCP 读取这条记录的最新提案和已确认内容。"

  for {type, domain} <- [fact: Facts, habit: Habits] do
    @type_under_test type
    @domain domain

    test "#{type}: an old review link still dispatches only a resource target after a newer proposal",
         %{conn: conn} do
      type = @type_under_test
      domain = @domain
      author = insert(:multica_agent)
      audit = %{actor_id: author.id, channel: "mcp"}
      actor = insert(:multica_agent)
      other_actor = insert(:multica_agent)
      event = "#{type}.resource_exploration_requested"
      subscribe(event)

      {id, original} = register(type, domain, audit)
      confirm(domain, id, original, nil, audit)
      current = propose(domain, id, original, "Second confirmed text", audit)
      confirm(domain, id, current, original, audit)

      history_path = "/api/v1/#{type}s/#{id}/revisions/#{original}/approval"

      assert %{"classification" => "historical_confirmed", "reviewable" => false} =
               conn |> get(history_path) |> json_response(200)

      # The user opened exploration from the old link before this proposal arrived.
      pending = propose(domain, id, current, "New pending text", audit)
      before = snapshot(conn, type, id, [original, current, pending])
      path = "/api/v1/#{type}s/#{id}/exploration-requests"
      params = %{request_id: "click-1", target_actor_id: actor.id, guidance: @default_guidance}

      assert %{"status" => "submitted", "receipt_id" => first} =
               post_json(conn, path, params, 200)

      assert post_json(conn, path, params, 200) == %{
               "status" => "submitted",
               "receipt_id" => first
             }

      for changed <- [
            %{params | target_actor_id: other_actor.id},
            %{params | guidance: "Changed"}
          ] do
        assert %{"error" => "request_id_conflict"} = post_json(conn, path, changed, 409)
      end

      explicit = "  请查历史修订 #{original}，并对照当时的证据。\n"

      assert %{"receipt_id" => second} =
               post_json(conn, path, %{params | request_id: "click-2", guidance: explicit}, 200)

      for {receipt_id, guidance} <- [{first, @default_guidance}, {second, explicit}] do
        receipt = Repo.get!(Receipt, receipt_id)
        assert receipt.type == event
        assert :ok = ProcessEvent.perform(Repo.get!(Oban.Job, receipt.job_id))

        delivery =
          Repo.one!(
            from(d in Delivery,
              join: i in Instance,
              on: d.instance_id == i.id,
              where: i.receipt_id == ^receipt_id
            )
          )

        job = Repo.get!(Oban.Job, delivery.job_id)
        assert :ok = Deliver.perform(%{job | attempt: 1})
        assert_receive {:notification, envelope}

        assert envelope == %{
                 "event_id" => receipt.event_id,
                 "source" => "pmo",
                 "type" => event,
                 "payload" => %{
                   "resource_id" => id,
                   "target_actor_id" => actor.id,
                   "guidance" => guidance
                 }
               }
      end

      assert Repo.aggregate(from(r in Receipt, where: r.type == ^event), :count) == 2
      assert Repo.aggregate(Delivery, :count) == 2
      refute Repo.exists?(from(r in Receipt, where: r.type == "fact.exploration_requested"))
      refute Repo.exists?(FactExploration)
      assert snapshot(conn, type, id, [original, current, pending]) == before
    end
  end

  test "requires Web authorization, a typed active record and an available directory Actor",
       %{conn: conn, current_actor: owner} do
    actor = insert(:multica_agent)
    audit = %{actor_id: actor.id, channel: "mcp"}
    {id, revision} = register(:fact, Facts, audit)
    path = "/api/v1/facts/#{id}/exploration-requests"
    archived = insert(:multica_agent, enabled: false, archived_at: DateTime.utc_now())
    attrs = %{request_id: "retry", target_actor_id: actor.id, guidance: @default_guidance}

    assert %{"error" => "unauthorized"} = post_json(build_conn(), path, attrs, 401)

    assert %{"error" => "not_found"} =
             post_json(conn, "/api/v1/habits/#{id}/exploration-requests", attrs, 404)

    for invalid <- [
          Map.delete(attrs, :target_actor_id),
          Map.put(attrs, :revision_id, revision),
          Map.put(attrs, :guidance, "   "),
          Map.put(attrs, :guidance, String.duplicate("查", 2731))
        ] do
      assert %{"error" => "validation_error"} = post_json(conn, path, invalid, 422)
    end

    for id <- [owner.id, archived.id, Ecto.UUID.generate()] do
      assert %{"error" => "ineligible_exploration_actor"} =
               post_json(conn, path, %{attrs | target_actor_id: id}, 422)
    end

    refute Repo.exists?(
             from(r in Receipt, where: r.type == "fact.resource_exploration_requested")
           )

    # Failed submissions do not consume the idempotency key. Rejected revisions
    # (including a rejected first draft with no current or pending pointer) are not a gate.
    assert {:ok, _} = Facts.reject(%{id: id, revision_id: revision}, audit)
    assert %{"status" => "submitted"} = post_json(conn, path, attrs, 200)

    assert {:ok, _} = Facts.archive(%{ids: [id]}, audit)

    assert %{"error" => "fact_archived"} =
             post_json(conn, path, %{attrs | request_id: "new-after-archive"}, 409)
  end

  defp register(type, domain, audit) do
    attrs = %{statement: "Original text", request_id: "registration"}
    attrs = if type == :fact, do: Map.put(attrs, :subject, "Topic"), else: attrs
    assert {:ok, result} = LegacyKnowledgeFixture.register(domain, attrs, audit)
    {Map.fetch!(result, "#{type}_id"), result["pending_revision_id"]}
  end

  defp confirm(domain, id, revision, base, audit) do
    assert {:ok, %{status: "confirmed"}} =
             domain.confirm(
               %{id: id, revision_id: revision, expected_current_revision_id: base},
               audit
             )
  end

  defp propose(domain, id, base, text, audit) do
    assert {:ok, %{"revision_id" => revision}} =
             LegacyKnowledgeFixture.propose(
               domain,
               %{id: id, base_revision_id: base, statement: text, request_id: text},
               audit
             )

    revision
  end

  defp snapshot(conn, type, id, revisions) do
    detail = conn |> get("/api/v1/knowledge-library?tab=#{type}&id=#{id}") |> json_response(200)

    approvals =
      for revision <- revisions do
        conn |> get("/api/v1/#{type}s/#{id}/revisions/#{revision}/approval") |> json_response(200)
      end

    {detail, approvals}
  end

  defp post_json(conn, path, body, code), do: conn |> post(path, body) |> json_response(code)

  defp subscribe(event) do
    assert %{type: event, source: "pmo"} in Routing.events()
    parent = self()

    plug = fn conn, _ ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:notification, Jason.decode!(body)})
      Plug.Conn.send_resp(conn, 204, "")
    end

    server =
      start_supervised!({Bandit, ip: {127, 0, 0, 1}, port: 0, startup_log: false, plug: plug})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    assert {:ok, %{id: target}} =
             Targets.register(%{
               "channel" => "webhook",
               "name" => "Isolated exploration receiver",
               "destination_url" => "http://127.0.0.1:#{port}/receive"
             })

    assert {:ok, _} =
             Routing.create(%{
               "name" => "Exploration test",
               "enabled" => true,
               "target_ids" => [target],
               "events" => [event]
             })
  end
end
