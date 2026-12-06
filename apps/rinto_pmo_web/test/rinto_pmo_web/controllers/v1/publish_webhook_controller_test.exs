defmodule RintoPMOWeb.V1.PublishWebhookControllerTest do
  use RintoPMOWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.{Actors, Annotations, Documents, PublishWebhooks, Repo}
  alias RintoPMO.PublishWebhooks.{Attempt, Delivery, Worker}

  setup do
    stub_with(RintoPMO.AnnotationsMock, Annotations)
    stub_with(RintoPMO.ActorsMock, Actors)
    test_pid = self()
    seen = start_supervised!({Agent, fn -> MapSet.new() end})

    server =
      start_supervised!(
        {Bandit,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         plug: {&receive_webhook/2, {test_pid, seen}}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{url: "http://localhost:#{port}"}
  end

  test "a publication sends the accepted subset once per matching enabled rule", ctx do
    project = insert(:project)
    a = rule(ctx, "A", "/ok", scope: :project, project_id: project.id)
    b = rule(ctx, "B", "/fail")
    _disabled = rule(ctx, "C", "/ok", enabled: false)
    _other = rule(ctx, "D", "/ok", scope: :project, project_id: insert(:project).id)

    document = document(ctx, project)
    title = propose(document, :title, "Approved title")
    [first, second, third] = document.latest_revision.blocks
    taken = propose(document, first.block_id, "## Approved")
    left = propose(document, second.block_id, "## Still live")
    satisfied = propose(document, third.block_id, "## Written Directly")
    {:ok, _} = Documents.stage_proposal(document, left.id, true)

    {:ok, revision} =
      Documents.create_revision(document, %{
        base_revision_id: document.latest_revision.id,
        block_ops: [
          %{
            op: :update,
            block_id: third.block_id,
            actor_id: ctx.current_actor.id,
            content: "## Written Directly"
          }
        ]
      })

    document = %{document | latest_revision: revision}
    assert Repo.aggregate(Delivery, :count) == 0

    ids = [title.id, taken.id]

    assert {:ok, publication} =
             Documents.commit_proposals(
               document,
               publish_attrs(ctx, document, ids ++ [satisfied.id])
             )

    assert publication.accepted == ids
    assert publication.already_applied == [satisfied.id]
    assert %{success: 2} = Oban.drain_queue(queue: :publish_webhooks)

    assert_receive {:webhook, "/ok", headers_a, body, _}
    assert_receive {:webhook, "/fail", headers_b, ^body, _}
    assert ["application/json"] = values(headers_a, "content-type")

    assert %{
             "schema_version" => 1,
             "test" => false,
             "event" => "document.published",
             "event_id" => event_id,
             "occurred_at" => timestamp,
             "project_id" => project_id,
             "document_id" => document_id,
             "revision_id" => revision_id,
             "uri" => uri,
             "web_url" => web_url,
             "accepted_proposal_ids" => ^ids
           } = JSON.decode!(body)

    assert {:ok, _, 0} = DateTime.from_iso8601(timestamp)
    assert project_id == project.id
    assert document_id == document.id
    assert revision_id == publication.revision.id
    assert event_id == revision_id
    assert uri == "rinto://document/#{document.id}"
    assert web_url == "https://pmo.example.test:8443/r/document/#{document.id}"

    [id_a] = values(headers_a, "idempotency-key")
    [id_b] = values(headers_b, "idempotency-key")
    assert id_a != id_b

    assert {:ok, %{rule_id: rule_a, event_id: ^event_id, status: :succeeded, attempts: [success]}} =
             PublishWebhooks.get_delivery(id_a)

    assert {:ok, %{rule_id: rule_b, event_id: ^event_id, status: :failed, attempts: [failure]}} =
             PublishWebhooks.get_delivery(id_b)

    assert rule_a == a.id
    assert rule_b == b.id
    assert success.http_status == 204
    assert failure.http_status == 503
    assert Repo.aggregate(Delivery, :count) == 2

    assert {:ok, _} = PublishWebhooks.update_rule(b.id, %{enabled: false})
    assert {:error, :webhook_rule_unavailable} = PublishWebhooks.retry_delivery(id_b)

    updated_url = String.replace(ctx.url, "localhost", "127.0.0.1") <> "/ok"

    assert {:ok, _} =
             PublishWebhooks.update_rule(b.id, %{enabled: true, destination_url: updated_url})

    assert {:ok, _} = PublishWebhooks.retry_delivery(id_b)
    assert {:error, :webhook_delivery_not_failed} = PublishWebhooks.retry_delivery(id_b)
    assert %{success: 1} = Oban.drain_queue(queue: :publish_webhooks)
    assert_receive {:webhook, "/ok", retry_headers, ^body, _}
    assert [^id_b] = values(retry_headers, "idempotency-key")

    assert {:ok, %{status: :succeeded, attempts: [^failure, retry]}} =
             PublishWebhooks.get_delivery(id_b)

    assert retry.http_status == 204
    assert retry.destination_changed
    assert retry.destination_host == "127.0.0.1"
    assert failure.destination_host == "localhost"
    assert ["127.0.0.1:" <> _port] = values(retry_headers, "host")
    assert {:error, :webhook_delivery_not_failed} = PublishWebhooks.retry_delivery(id_b)
    refute_receive {:webhook, _, _, _, _}
  end

  test "batch rollback and actions without an accepted proposal enqueue nothing", ctx do
    one = document(ctx, insert(:project))
    two = document(ctx, insert(:project))
    [one, two] = Enum.sort_by([one, two], & &1.id)
    a = rule(ctx, "A", "/ok", scope: :project, project_id: one.project_id)
    b = rule(ctx, "B", "/ok", scope: :project, project_id: two.project_id)
    second = propose(two, :title, "New title two")
    alias RintoPMO.Documents.WorkingCopies

    assert {:ok, formal} = Documents.formalize_document(one)

    assert {:ok, _} =
             WorkingCopies.save(formal, ctx.current_actor, %{
               "base_revision_id" => one.latest_revision.id,
               "version" => 0,
               "title" => "New title one"
             })

    assert {:ok, %{proposals: [%{"id" => first_id}]}} = WorkingCopies.review(formal)
    assert Repo.aggregate(Delivery, :count) == 0

    first_entry = {one, Map.put(publish_attrs(ctx, one, [first_id]), :working_changes, true)}
    second_attrs = publish_attrs(ctx, two, [second.id])
    second_stale = {two, %{second_attrs | base_revision_id: UUIDv7.generate()}}

    assert {:error, :stale_document, %{document_id: failed_document}} =
             Documents.commit_many([first_entry, second_stale])

    assert failed_document == two.id
    assert Repo.aggregate(Delivery, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
    assert %{success: 0} = Oban.drain_queue(queue: :publish_webhooks)
    refute_receive {:webhook, _, _, _, _}

    assert {:ok, [left, right]} = Documents.commit_many([first_entry, {two, second_attrs}])
    assert %{success: 2} = Oban.drain_queue(queue: :publish_webhooks)
    left_id = left.revision.id
    right_id = right.revision.id

    assert [%{event_id: ^left_id, rule_id: id_a}, %{event_id: ^right_id, rule_id: id_b}] =
             Repo.all(from(delivery in Delivery, order_by: delivery.event_id))

    assert {id_a, id_b} == {a.id, b.id}

    current = Documents.get_document!(two.id)
    same = propose(current, :title, "Written directly")

    assert {:ok, revision} =
             Documents.create_revision(current, %{
               title: "Written directly",
               base_revision_id: current.latest_revision.id
             })

    current = %{current | latest_revision: revision}

    assert {:ok, %{result: :already_applied, accepted: []}} =
             Documents.commit_proposals(two, publish_attrs(ctx, current, [same.id]))

    assert Repo.aggregate(Delivery, :count) == 2
    assert %{success: 0} = Oban.drain_queue(queue: :publish_webhooks)
  end

  test "two concurrent retry transactions append one attempt", ctx do
    owner = self()

    {rule, delivery} =
      Sandbox.unboxed_run(Repo, fn ->
        rule = rule(ctx, "Concurrent", "/fail")
        {:ok, delivery} = PublishWebhooks.test_rule(rule.id)
        {rule, delivery}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        jobs =
          Repo.all(
            from(attempt in Attempt,
              where: attempt.delivery_id == ^delivery.id,
              select: attempt.job_id
            )
          )

        Repo.delete_all(from(row in Delivery, where: row.id == ^delivery.id))
        Repo.delete_all(from(job in Oban.Job, where: job.id in ^jobs))
        PublishWebhooks.delete_rule(rule.id)
      end)
    end)

    Sandbox.unboxed_run(Repo, fn ->
      attempt = Repo.get_by!(Attempt, delivery_id: delivery.id)

      assert {:ok, _} =
               PublishWebhooks.finish_attempt(delivery.id, attempt.id, %{
                 status: :failed,
                 http_status: 503
               })

      assert {:ok, _} = PublishWebhooks.update_rule(rule.id, %{destination_url: ctx.url <> "/ok"})
    end)

    supervisor = start_supervised!(Task.Supervisor)

    attempts =
      for _ <- 1..2 do
        Task.Supervisor.async_nolink(supervisor, fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(owner, {:ready, self()})

            receive do
              :retry -> PublishWebhooks.retry_delivery(delivery.id)
            end
          end)
        end)
      end

    assert_receive {:ready, first}
    assert_receive {:ready, second}
    send(first, :retry)
    send(second, :retry)

    assert [{:error, :webhook_delivery_not_failed}, {:ok, %{id: id}}] =
             attempts |> Task.await_many() |> Enum.sort()

    assert id == delivery.id

    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, %{attempt_count: 2, status: :queued, attempts: [_, retry]}} =
               PublishWebhooks.get_delivery(delivery.id)

      assert retry.number == 2
      assert retry.destination_changed
    end)
  end

  test "a job interrupted after receipt resumes with the stored key, body and destination", ctx do
    rule = rule(ctx, "Restart", "/hold")
    document = document(ctx, insert(:project))
    title = propose(document, :title, "Accepted before restart")

    assert {:ok, _} =
             Documents.commit_proposals(document, publish_attrs(ctx, document, [title.id]))

    delivery = Repo.one!(Delivery)
    assert {:ok, _} = PublishWebhooks.update_rule(rule.id, %{destination_url: ctx.url <> "/fail"})

    job = Repo.one!(from(job in Oban.Job, where: job.queue == "publish_webhooks"))
    attempted_at = DateTime.add(DateTime.utc_now(), -3601, :second)

    job =
      job
      |> Ecto.Changeset.change(state: "executing", attempted_at: attempted_at, attempt: 1)
      |> Repo.update!()

    pid = start_supervised!({Task, fn -> Worker.perform(job) end})
    monitor = Process.monitor(pid)
    assert_receive {:webhook, "/hold", first_headers, body, receiver}
    assert {:ok, %{status: :sending}} = PublishWebhooks.get_delivery(delivery.id)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    send(receiver, :reply)

    assert {:ok, [%{state: "available"}]} =
             Oban.Engine.rescue_jobs(Oban.config(), Oban.Job, rescue_after: :timer.hours(1))

    assert %{success: 1} = Oban.drain_queue(queue: :publish_webhooks)
    assert_receive {:webhook, "/hold", retry_headers, ^body, _}
    assert [delivery.id] == values(first_headers, "idempotency-key")
    assert [delivery.id] == values(retry_headers, "idempotency-key")
    assert_receive :accepted_once
    refute_receive :accepted_once

    assert {:ok, %{status: :succeeded, attempts: [interrupted, resumed]}} =
             PublishWebhooks.get_delivery(delivery.id)

    assert %{number: 1, error: "worker_interrupted", destination_host: "localhost"} = interrupted

    assert %{
             number: 2,
             http_status: 204,
             destination_host: "localhost",
             destination_changed: false
           } = resumed
  end

  test "authenticated rule configuration and test history expose only the host",
       %{conn: conn} = ctx do
    path = ~p"/api/v1/publish_webhook_rules"
    assert build_conn() |> get(path) |> json_response(401)

    destination = ctx.url <> "/fail?token=private-webhook-value"
    attrs = %{name: "Sandbox", scope: "all", destination_url: destination}

    log =
      capture_log([level: :debug], fn ->
        assert %{
                 "data" =>
                   %{"id" => id, "enabled" => false, "destination_host" => "localhost"} = created
               } =
                 conn |> post(path, attrs) |> json_response(201)

        refute Map.has_key?(created, "destination_url")
        refute Map.has_key?(created, "destination")
        rule = Repo.get!(PublishWebhooks.Rule, id)
        refute String.contains?(rule.destination, "private-webhook-value")

        assert %{"data" => [%{"id" => ^id}]} = conn |> get(path) |> json_response(200)

        assert %{"data" => %{"name" => "Updated"}} =
                 conn
                 |> patch(~p"/api/v1/publish_webhook_rules/#{id}", %{name: "Updated"})
                 |> json_response(200)

        assert %{"error" => "validation_error"} =
                 conn
                 |> patch(~p"/api/v1/publish_webhook_rules/#{id}", %{destination_url: nil})
                 |> json_response(422)

        assert %{"data" => %{"id" => delivery_id, "status" => "queued"}} =
                 conn |> post(~p"/api/v1/publish_webhook_rules/#{id}/test") |> json_response(202)

        assert %{"data" => %{"id" => second_id}} =
                 conn |> post(~p"/api/v1/publish_webhook_rules/#{id}/test") |> json_response(202)

        assert second_id != delivery_id
        assert %{success: 2} = Oban.drain_queue(queue: :publish_webhooks)
        assert_receive {:webhook, "/fail", headers, body, _}
        assert_receive {:webhook, "/fail", second_headers, second_body, _}

        assert Enum.sort(
                 values(headers, "idempotency-key") ++ values(second_headers, "idempotency-key")
               ) ==
                 Enum.sort([delivery_id, second_id])

        assert %{
                 "test" => true,
                 "accepted_proposal_ids" => [proposal_id],
                 "document_id" => document_id
               } =
                 JSON.decode!(body)

        assert Map.take(JSON.decode!(body), ["uri", "web_url"]) == %{}
        assert {:ok, _} = Ecto.UUID.cast(proposal_id)
        assert {:ok, _} = Ecto.UUID.cast(document_id)
        refute JSON.decode!(body)["event_id"] == JSON.decode!(second_body)["event_id"]

        list =
          ~p"/api/v1/publish_webhook_deliveries?rule_id=#{id}&status=failed&test=true&per_page=1"

        assert %{"data" => [%{"id" => ^second_id}], "page" => 1, "has_more" => true} =
                 conn |> get(list) |> json_response(200)

        assert %{"data" => [%{"id" => ^delivery_id}], "page" => 2, "has_more" => false} =
                 conn |> get(list <> "&page=2") |> json_response(200)

        detail = ~p"/api/v1/publish_webhook_deliveries/#{delivery_id}"

        assert %{
                 "data" => %{
                   "attempts" => [%{"destination_host" => "localhost", "http_status" => 503}]
                 }
               } =
                 result = conn |> get(detail) |> json_response(200)

        refute JSON.encode!(result) =~ "private-webhook-value"

        assert %{"data" => %{"enabled" => true}} =
                 conn
                 |> patch(~p"/api/v1/publish_webhook_rules/#{id}", %{
                   enabled: true,
                   destination_url: ctx.url <> "/ok"
                 })
                 |> json_response(200)

        assert %{"data" => %{"id" => ^delivery_id, "status" => "queued"}} =
                 conn |> post(detail <> "/retry") |> json_response(202)

        assert %{"error" => "webhook_delivery_not_failed"} =
                 conn |> post(detail <> "/retry") |> json_response(409)

        assert %{success: 1} = Oban.drain_queue(queue: :publish_webhooks)

        assert response(conn |> delete(~p"/api/v1/publish_webhook_rules/#{id}"), 204) == ""
        assert %{"data" => %{"status" => "succeeded"}} = conn |> get(detail) |> json_response(200)

        assert %{"error" => "webhook_rule_unavailable"} =
                 conn
                 |> post(~p"/api/v1/publish_webhook_deliveries/#{second_id}/retry")
                 |> json_response(409)

        assert %{"error" => "not_found"} =
                 conn
                 |> get(~p"/api/v1/publish_webhook_deliveries/#{UUIDv7.generate()}")
                 |> json_response(404)
      end)

    refute log =~ "private-webhook-value"
  end

  test "recovery and 30-day retention preserve unfinished deliveries and source records", ctx do
    rule = rule(ctx, "Retention", "/ok")
    document = document(ctx, insert(:project))
    title = propose(document, :title, "Approved")

    assert {:ok, _} =
             Documents.commit_proposals(document, publish_attrs(ctx, document, [title.id]))

    [finished] = Repo.all(Delivery)
    assert %{success: 1} = Oban.drain_queue(queue: :publish_webhooks)

    {:ok, recent} = PublishWebhooks.test_rule(rule.id)
    assert %{success: 1} = Oban.drain_queue(queue: :publish_webhooks)
    {:ok, queued} = PublishWebhooks.test_rule(rule.id)
    {:ok, sending} = PublishWebhooks.test_rule(rule.id)
    {:ok, interrupted} = PublishWebhooks.test_rule(rule.id)

    sending_job = Repo.get_by!(Attempt, delivery_id: sending.id).job_id
    assert {:ok, {_, _}} = PublishWebhooks.begin_attempt(sending.id, sending_job)
    interrupted_job = Repo.get_by!(Attempt, delivery_id: interrupted.id).job_id

    Repo.get!(Oban.Job, interrupted_job)
    |> Ecto.Changeset.change(state: "discarded")
    |> Repo.update!()

    assert :ok = PublishWebhooks.mark_interrupted_attempts()

    assert {:ok, %{status: :failed, attempts: [%{error: "worker_interrupted"}]}} =
             PublishWebhooks.get_delivery(interrupted.id)

    now = DateTime.utc_now()
    old = DateTime.add(now, -30, :day)

    for delivery <- [finished, queued, sending] do
      delivery |> Ecto.Changeset.change(inserted_at: old, finished_at: old) |> Repo.update!()
    end

    assert {1, _} = PublishWebhooks.prune(now)
    assert {:error, :not_found} = PublishWebhooks.get_delivery(finished.id)
    refute Repo.exists?(from(attempt in Attempt, where: attempt.delivery_id == ^finished.id))
    assert {:ok, %{status: :queued}} = PublishWebhooks.get_delivery(queued.id)
    assert {:ok, %{status: :sending}} = PublishWebhooks.get_delivery(sending.id)
    assert {:ok, %{status: :succeeded}} = PublishWebhooks.get_delivery(recent.id)
    assert {:ok, _} = PublishWebhooks.get_rule(rule.id)
    assert Documents.get_document!(document.id).id == document.id
    assert Repo.get!(Documents.BlockProposal, title.id).status == :accepted
  end

  test "delivery refuses private addresses and redirects", ctx do
    assert {:error, _} =
             PublishWebhooks.create_rule(%{
               name: "Private",
               scope: :all,
               destination_url: "http://192.168.1.4/fail"
             })

    assert {:error, :destination_blocked} =
             PublishWebhooks.Destination.resolve("http://[::ffff:127.0.0.1]/fail")

    assert {:error, :destination_blocked} =
             PublishWebhooks.Destination.resolve("http://2130706433/fail")

    rule = rule(ctx, "Redirect", "/redirect")
    {:ok, delivery} = PublishWebhooks.test_rule(rule.id)
    assert %{success: 1} = Oban.drain_queue(queue: :publish_webhooks)
    assert_receive {:webhook, "/redirect", _, _, _}
    refute_receive {:webhook, "/ok", _, _, _}

    assert {:ok, %{status: :failed, attempts: [%{http_status: 307}]}} =
             PublishWebhooks.get_delivery(delivery.id)
  end

  defp receive_webhook(conn, {test_pid, seen}) do
    {:ok, body, conn} = read_body(conn)
    send(test_pid, {:webhook, conn.request_path, conn.req_headers, body, self()})

    case conn.request_path do
      "/redirect" ->
        conn |> put_resp_header("location", "/ok") |> send_resp(307, "")

      "/fail" ->
        send_resp(conn, 503, "ignored response body")

      "/hold" ->
        [key] = get_req_header(conn, "idempotency-key")
        first? = Agent.get_and_update(seen, &{not MapSet.member?(&1, key), MapSet.put(&1, key)})

        if first? do
          send(test_pid, :accepted_once)

          receive do
            :reply -> :ok
          after
            5_000 -> :ok
          end
        end

        send_resp(conn, 204, "")

      "/ok" ->
        send_resp(conn, 204, "")
    end
  end

  defp values(headers, key), do: for({^key, value} <- headers, do: value)

  defp rule(ctx, name, path, opts \\ []) do
    attrs = %{name: name, enabled: true, scope: :all, destination_url: ctx.url <> path}
    {:ok, rule} = PublishWebhooks.create_rule(Map.merge(attrs, Map.new(opts)))
    rule
  end

  defp document(ctx, project) do
    {:ok, document} =
      Documents.create_document(%{
        title: "Document",
        project_id: project.id,
        actor_id: ctx.current_actor.id,
        markdown: "## Original One\n\n## Original Two\n\n## Original Three"
      })

    document
  end

  defp propose(document, target, content) do
    attrs = %{
      agent_id: insert(:multica_agent).id,
      content: content,
      base_revision_id: document.latest_revision.id
    }

    {:ok, %{proposals: [proposal]}} =
      case target do
        :title -> Documents.propose_title(document, attrs)
        block_id -> Documents.propose_block(document, Map.put(attrs, :block_id, block_id))
      end

    proposal
  end

  defp publish_attrs(ctx, document, ids) do
    %{
      actor_id: ctx.current_actor.id,
      base_revision_id: document.latest_revision.id,
      proposal_ids: ids
    }
  end
end
