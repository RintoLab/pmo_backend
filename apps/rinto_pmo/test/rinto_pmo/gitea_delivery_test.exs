defmodule RintoPMO.GiteaDeliveryTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.EventBus
  alias RintoPMO.EventBus.{Attempt, Deliver, Delivery, GiteaAssociation, History, Receipt, Target}
  alias RintoPMO.EventBus.{GiteaContext, InboundWebhooks, ProcessEvent, Routing, Targets}
  alias RintoPMO.Notify
  alias RintoPMO.Notify.Bot

  @fixture Path.expand("../../../rinto_pmo_web/test/fixtures/gitea_workflow_run.json", __DIR__)
  @base "https://gitea.example/git"
  @repo @base <> "/rinto/example"
  @started "gitea.workflow_run.started"
  @completed "gitea.workflow_run.completed"

  setup do
    ingress = inbound()
    old = Application.get_env(:rinto_pmo, Notify, [])
    old_bases = Application.get_env(:rinto_pmo, :gitea_browser_bases, %{})
    Application.put_env(:rinto_pmo, Notify, req_options: [plug: {Req.Test, __MODULE__}])
    bases(%{})
    Req.Test.set_req_test_to_shared()

    on_exit(fn ->
      Application.put_env(:rinto_pmo, Notify, old)
      bases(old_bases)
    end)

    %{ingress: ingress}
  end

  test "the same confirmed card is patched with native destinations and frozen completion data",
       %{ingress: id} do
    target = target("A")
    rule([id], [target])

    stub(fn
      conn, "POST", %{"uuid" => uuid} -> sent(conn, "om-" <> uuid)
      conn, "PATCH", _ -> Req.Test.json(conn, %{code: 0, data: %{}})
    end)

    start_id = submit(id, :start)
    assert %{success: 2} = drain()

    assert_receive {:feishu, "POST", "/open-apis/im/v1/messages", ["Bearer token-A"],
                    %{"uuid" => uuid, "receive_id" => "A", "msg_type" => "interactive"}, start}

    assert card_links(start) == {
             %{"查看运行" => @repo <> "/actions/runs/271", "打开仓库" => @repo},
             [
               @repo,
               @repo <> "/pulls/35",
               @repo <> "/actions/runs/271"
             ]
           }

    assert card_json(start) =~ "[&#35;42](#{@repo}/actions/runs/271)"
    assert card_json(start) =~ "◷ 已开始"
    refute card_json(start) =~ "耗时"

    terminal =
      body(:finish)
      |> update_in(
        ["workflow_run"],
        &Map.drop(&1, ["display_title", "head_branch", "head_sha", "started_at"])
      )
      |> Map.delete("pull_request")

    finish_id = accepted(id, terminal)
    assert %{success: 2} = drain()
    original = "/open-apis/im/v1/messages/om-" <> uuid
    assert_receive {:feishu, "PATCH", ^original, ["Bearer token-A"], patch_body, final}
    assert Map.keys(patch_body) == ["content"]
    assert final["config"]["update_multi"]
    assert [%{"text" => %{"content" => "CI"}} | _] = final["elements"]
    refute card_json(final) =~ "工作流：CI"
    refute card_json(final) =~ "提交："
    refute card_json(final) =~ "PR："
    assert card_json(final) =~ "✓ 成功"
    assert card_json(final) =~ "23:14 UTC+08:00 · 耗时 2 分 34 秒"
    assert_receive_nothing()

    assert [%{start_delivery_id: ^uuid, terminal_mode: "patch"}] = Repo.all(GiteaAssociation)

    assert [%{detail: %{"operation" => "patch", "http_status" => 200, "message_id" => message}}] =
             attempts(delivery(finish_id))

    assert message == "om-" <> uuid
    assert %{outcome: "succeeded"} = delivery(start_id)
    assert {:ok, %{receipt_id: ^finish_id, duplicate: true}} = inbound_submit(id, terminal)
    assert %{success: 0} = drain()
  end

  test "replay uses the original link policy, canonical map, PR order and timezone", %{
    ingress: id
  } do
    rule([id], [target("A")])
    stub(fn conn, "POST", _ -> sent(conn, "om-A") end)
    prs = for n <- [8, 2, 5, 2, 1], do: %{"number" => n, "url" => "https://private.example/api"}
    event = put_in(Map.delete(body(:start), "pull_request")["workflow_run"]["pull_requests"], prs)
    receipt = accepted(id, event)

    assert %{
             card_version: 3,
             card_context: %{"prs" => [1, 2, 5, 8], "links" => %{"repository" => @repo}},
             card_browser_base: nil
           } =
             Repo.get!(Receipt, receipt)

    bases(%{id => "https://changed.example/gitea"})

    same =
      event
      |> put_in(["workflow_run", "started_at"], "2026-12-03T23:14:00+08:00")
      |> update_in(["workflow_run", "pull_requests"], &Enum.reverse/1)

    assert {:ok, %{receipt_id: ^receipt, duplicate: true}} = inbound_submit(id, same)

    assert {:error, :idempotency_conflict} =
             inbound_submit(id, put_in(same["workflow_run"]["display_title"], "new title"))

    assert %{success: 2} = drain()
    assert_receive {:feishu, "POST", _, _, _, card}
    run_url = @repo <> "/actions/runs/271"
    assert card_links(card) == {%{"查看运行" => run_url, "打开仓库" => @repo}, [@repo, run_url]}
    assert card_json(card) =~ "PR：#1 #2 #5，共 4 个"
    refute card_json(card) =~ "private.example"
  end

  test "legacy digest keeps ignoring new fields, and old cards are not guessed from delivery logs",
       %{ingress: id} do
    rule([id], [target("A")])
    stub(fn conn, "POST", _ -> sent(conn, "om-old") end)
    receipt_id = submit(id, :start)
    receipt = Repo.get!(Receipt, receipt_id)

    digest =
      :crypto.hash(
        :sha256,
        Jason.encode!([1, receipt.type, Jason.OrderedObject.new(Enum.sort(receipt.payload))])
      )

    Repo.update!(
      change(receipt,
        card_version: nil,
        card_context: nil,
        card_browser_base: nil,
        digest: digest
      )
    )

    assert {:ok, %{receipt_id: ^receipt_id, duplicate: true}} =
             inbound_submit(id, put_in(body(:start)["workflow_run"]["display_title"], "changed"))

    assert %{success: 2} = drain()
    assert_receive {:feishu, "POST", _, _, _, _legacy_card}
    refute Repo.exists?(GiteaAssociation)

    submit(id, :finish)
    assert %{success: 2} = drain()
    assert_receive {:feishu, "POST", _, _, _, final}
    assert card_json(final) =~ "✓ 成功"
    assert_receive_nothing()
  end

  test "historical v2 receipts replay under their snapshot base, not current config", %{
    ingress: id
  } do
    bases(%{id => @base})
    receipt = submit(id, :start)
    as_v2(receipt, @base)

    bases(%{id => "https://changed.example/gitea"})
    assert {:ok, %{receipt_id: ^receipt, duplicate: true}} = inbound_submit(id, body(:start))

    same_run = put_in(body(:start)["workflow_run"]["html_url"], @repo <> "/actions/runs/271")
    assert {:ok, %{receipt_id: ^receipt, duplicate: true}} = inbound_submit(id, same_run)

    untrusted = put_in(body(:start)["workflow_run"]["html_url"], "https://other.example/run")
    assert {:error, :idempotency_conflict} = inbound_submit(id, untrusted)

    retitled = put_in(body(:start)["workflow_run"]["display_title"], "new title")
    assert {:error, :idempotency_conflict} = inbound_submit(id, retitled)
    assert %{card_version: 2, card_browser_base: @base} = Repo.get!(Receipt, receipt)
  end

  test "historical v2 receipts without a base keep ignoring links when replayed", %{ingress: id} do
    receipt = submit(id, :start)
    refute as_v2(receipt, nil)["links"]

    moved = put_in(body(:start)["workflow_run"]["html_url"], "https://other.example/run")
    assert {:ok, %{receipt_id: ^receipt, duplicate: true}} = inbound_submit(id, moved)

    assert {:error, :idempotency_conflict} =
             inbound_submit(id, put_in(body(:start)["workflow_run"]["display_title"], "x"))
  end

  test "pending v2 deliveries keep the legacy send-time recheck of the base", %{ingress: id} do
    rule([id], [target("A")])
    stub(fn conn, "POST", _ -> sent(conn, "om-v2") end)

    bases(%{id => @base})
    first = submit(id, :start)
    as_v2(first, @base)

    bases(%{})
    assert %{success: 2} = drain()
    assert_receive {:feishu, "POST", _, _, _, revoked}
    assert card_links(revoked) == {%{}, []}
    assert %{"tag" => "note"} = List.last(revoked["elements"])

    bases(%{id => @base})
    rerun = accepted(id, put_in(body(:start)["workflow_run"]["run_attempt"], 2))
    as_v2(rerun, @base)
    assert %{success: 2} = drain()
    assert_receive {:feishu, "POST", _, _, _, kept}
    run_url = @repo <> "/actions/runs/271"

    assert card_links(kept) ==
             {%{"查看运行" => run_url, "打开仓库" => @repo},
              [@repo, @repo <> "/commit/#{commit_sha()}", @repo <> "/pulls/35", run_url]}
  end

  test "v3 replay compares the destinations supplied by the webhook", %{ingress: id} do
    receipt = submit(id, :start)
    assert %{card_version: 3, card_browser_base: nil} = Repo.get!(Receipt, receipt)
    assert {:ok, %{receipt_id: ^receipt, duplicate: true}} = inbound_submit(id, body(:start))

    moved_run = put_in(body(:start)["workflow_run"]["html_url"], @repo <> "/actions/runs/272")
    assert {:error, :idempotency_conflict} = inbound_submit(id, moved_run)

    moved_repo = put_in(body(:start)["repository"]["html_url"], "https://gitea.example/git/other")
    assert {:error, :idempotency_conflict} = inbound_submit(id, moved_repo)
  end

  test "original message IDs are independent for attempts, inbound sources, targets and named rules",
       %{ingress: id} do
    a = target("A")
    b = target("B")
    second = inbound()
    rule([id, second], [a, b])
    rule([id, second], [a])

    stub(fn
      conn, "POST", %{"uuid" => uuid} -> sent(conn, "om-" <> uuid)
      conn, "PATCH", _ -> Req.Test.json(conn, %{code: 0})
    end)

    first = submit(id, :start)
    rerun = accepted(id, put_in(body(:start)["workflow_run"]["run_attempt"], 2))
    another = submit(second, :start)
    assert %{success: 12} = drain()
    for _ <- 1..9, do: assert_receive({:feishu, "POST", _, _, _, _})
    paths = for d <- deliveries(rerun), do: "/open-apis/im/v1/messages/om-" <> d.id

    refute Enum.any?(
             deliveries(first) ++ deliveries(another),
             &(("/open-apis/im/v1/messages/om-" <> &1.id) in paths)
           )

    finish = accepted(id, put_in(body(:finish)["workflow_run"]["run_attempt"], 2))
    assert %{success: 4} = drain()

    patches =
      for _ <- 1..3 do
        assert_receive {:feishu, "PATCH", path, auth, _, _}
        {path, auth}
      end

    assert Enum.sort(Enum.map(patches, &elem(&1, 0))) == Enum.sort(paths)

    assert Enum.frequencies_by(patches, &elem(&1, 1)) == %{
             ["Bearer token-A"] => 2,
             ["Bearer token-B"] => 1
           }

    assert Enum.all?(deliveries(finish), &(&1.outcome == "succeeded"))
    assert_receive_nothing()
  end

  test "completion-first reserves a terminal post and records a late start without I/O", %{
    ingress: id
  } do
    rule([id], [target("A")])
    stub(fn conn, "POST", _ -> sent(conn, "om-terminal") end)
    finish = submit(id, :finish)
    assert %{success: 2} = drain()
    assert_receive {:feishu, "POST", _, _, _, _}
    start = submit(id, :start)
    assert %{success: 2} = drain()
    assert_receive_nothing()
    assert %{outcome: "succeeded", reason: "superseded_by_completion"} = d = delivery(start)
    assert [%{state: "succeeded", detail: %{"operation" => "start_post"}}] = attempts(d)

    assert [%{message_id: nil, terminal_mode: "terminal_post", complete_delivery_id: complete}] =
             Repo.all(GiteaAssociation)

    assert delivery(finish).id == complete
  end

  test "in-flight start yields the queue without consuming a completion attempt", %{ingress: id} do
    rule([id], [target("A")])
    parent = self()

    stub(fn
      conn, "POST", _ ->
        send(parent, {:waiting_on_feishu, self()})

        receive do
          :release -> sent(conn, "om-in-flight")
        after
          2000 -> flunk("no simulated reply")
        end

      conn, "PATCH", _ ->
        Req.Test.json(conn, %{code: 0})
    end)

    start = route(id, :start)
    finish = route(id, :finish)
    task = Task.async(fn -> perform(start, 1) end)
    assert_receive {:waiting_on_feishu, worker}
    assert_receive {:feishu, "POST", _, _, _, _}
    assert {:snooze, _} = perform(finish, 1)
    assert attempts(finish) == []
    send(worker, :release)
    assert :ok = Task.await(task)
    assert :ok = perform(finish, 2, 6)
    assert_receive {:feishu, "PATCH", "/open-apis/im/v1/messages/om-in-flight", _, _, _}
    assert [%{number: 1, state: "succeeded"}] = attempts(finish)
    assert_receive_nothing()
  end

  test "late reply from a retired start worker cannot reopen the chosen terminal mode", %{
    ingress: id
  } do
    rule([id], [target("A")])
    start = route(id, :start)
    done = route(id, :finish)
    parent = self()
    start_uuid = start.id

    stub(fn
      conn, "POST", %{"uuid" => ^start_uuid} ->
        send(parent, {:waiting_on_feishu, self()})

        receive do
          :release -> sent(conn, "om-too-late")
        after
          2000 -> flunk("no simulated reply")
        end

      conn, "POST", _completion ->
        sent(conn, "om-terminal")
    end)

    running = Task.async(fn -> perform(start, 1) end)
    assert_receive {:waiting_on_feishu, worker}
    assert_receive {:feishu, "POST", _, _, %{"uuid" => ^start_uuid}, _}
    Repo.update!(change(Repo.get!(Oban.Job, start.job_id), state: "discarded"))
    assert :ok = perform(done, 1)
    assert_receive {:feishu, "POST", _, _, _, _}

    send(worker, :release)
    assert :ok = Task.await(running)
    assert [%{terminal_mode: "terminal_post", message_id: nil}] = Repo.all(GiteaAssociation)
    assert %{outcome: "sending", uncertain: true} = Repo.get!(Delivery, start_uuid)
    assert_receive_nothing()
  end

  test "start with no confirmed message ID settles before completion posts", %{ingress: id} do
    rule([id], [target("A")])
    start = route(id, :start)
    finish = route(id, :finish)
    start_uuid = start.id

    stub(fn
      conn, "POST", %{"uuid" => ^start_uuid} -> Req.Test.json(conn, %{code: 0, data: %{}})
      conn, "POST", _ -> sent(conn, "om-terminal")
    end)

    for n <- 1..5 do
      assert {:error, {:gitea_retry, "feishu_unconfirmed", 0, ^n}} = perform(start, n)
      assert_receive {:feishu, "POST", _, _, %{"uuid" => ^start_uuid}, _}
    end

    assert :ok = perform(finish, 1)
    assert_receive {:feishu, "POST", _, _, %{"uuid" => uuid}, _}
    assert uuid == finish.id
    assert %{outcome: "unconfirmed"} = Repo.get!(Delivery, start_uuid)
    assert_receive_nothing()
  end

  test "temporary PATCH failures honor Retry-After and retry the identical original content", %{
    ingress: id
  } do
    rule([id], [target("A")])
    start_card(id)
    counter = start_supervised!({Agent, fn -> 0 end})

    stub(fn conn, "PATCH", _ ->
      case Agent.get_and_update(counter, &{&1, &1 + 1}) do
        0 -> rate_limit(conn)
        1 -> Req.Test.json(conn, %{code: 0})
      end
    end)

    done = submit(id, :finish)
    assert %{success: 1, failure: 1} = drain()
    assert_receive {:feishu, "PATCH", path, _, body, _}
    job = Repo.get!(Oban.Job, delivery(done).job_id)
    assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) >= 995
    assert %{success: 1} = Oban.drain_queue(queue: :default, with_scheduled: true)
    assert_receive {:feishu, "PATCH", ^path, _, ^body, _}

    assert Enum.map(attempts(delivery(done)), &{&1.number, &1.state}) == [
             {1, "retry"},
             {2, "succeeded"}
           ]

    assert_receive_nothing()
  end

  for failure <- [:rate_limit, :recalled] do
    @failure failure
    test "certain PATCH #{@failure} moves once to terminal POST with continuous evidence", %{
      ingress: id
    } do
      rule([id], [target("A")])
      start_card(id)
      done = route(id, :finish)

      stub(fn
        conn, "PATCH", _ -> patch_failure(conn, @failure)
        conn, "POST", _ -> sent(conn, "om-fallback")
      end)

      count = if @failure == :rate_limit, do: 5, else: 1

      for n <- 1..count do
        reply = perform(done, n)
        if n == count, do: assert(reply == :ok), else: assert(match?({:error, _}, reply))
        assert_receive {:feishu, "PATCH", "/open-apis/im/v1/messages/om-original", _, _, _}
      end

      refute_received {:feishu, "POST", _, _, _, _}
      fallback = Repo.get!(Delivery, done.id)
      assert fallback.job_id != done.job_id
      assert fallback.attempt_offset == count
      assert :ok = perform(done, count + 1)
      assert :ok = perform(fallback, 1)
      assert_receive {:feishu, "POST", _, _, %{"uuid" => uuid}, _}
      assert uuid == done.id
      assert :ok = perform(fallback, 2)
      assert_receive_nothing()

      assert Enum.map(attempts(done), &{&1.number, &1.detail["operation"]}) ==
               Enum.map(1..count, &{&1, "patch"}) ++ [{count + 1, "terminal_post"}]
    end
  end

  test "an unknown PATCH stays unknown even after a definite rejection; it never posts", %{
    ingress: id
  } do
    rule_id = rule([id], [target("A")])
    start_card(id)
    done = route(id, :finish)
    stub(fn conn, "PATCH", _ -> Req.Test.transport_error(conn, :timeout) end)

    for n <- 1..4 do
      assert {:error, {:gitea_retry, "feishu_transport", 0, ^n}} = perform(done, n)
      assert_receive {:feishu, "PATCH", "/open-apis/im/v1/messages/om-original", _, _, _}
    end

    stub(fn conn, "PATCH", _ ->
      conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{code: 230_031})
    end)

    assert {:cancel, :rejected} = perform(done, 5)
    assert_receive {:feishu, "PATCH", "/open-apis/im/v1/messages/om-original", _, _, _}

    assert %{outcome: "unconfirmed", job_id: job_id, uncertain: true} =
             Repo.get!(Delivery, done.id)

    assert job_id == done.job_id
    assert {:error, :not_retryable} = History.retry(rule_id, done.id)
    assert_receive_nothing()
  end

  test "terminal POST retries reuse the same completion UUID and never revert to PATCH", %{
    ingress: id
  } do
    rule_id = rule([id], [target("A")])
    start_card(id)
    done = route(id, :finish)
    stub(fn conn, "PATCH", _ -> patch_failure(conn, :recalled) end)
    assert :ok = perform(done, 1)
    assert_receive {:feishu, "PATCH", _, _, _, _}

    fallback = Repo.get!(Delivery, done.id)
    uuid = done.id
    stub(fn conn, "POST", %{"uuid" => ^uuid} -> rate_limit(conn) end)

    for n <- 1..5 do
      assert {:error, {:gitea_retry, "feishu_rate_limited", 1000, ^n}} = perform(fallback, n)
      assert_receive {:feishu, "POST", _, _, %{"uuid" => ^uuid}, _}
    end

    assert %{outcome: "failed", uncertain: false} = Repo.get!(Delivery, uuid)
    assert {:ok, %{state: "pending", delivery_id: ^uuid}} = History.retry(rule_id, uuid)
    manual = Repo.get!(Delivery, uuid)
    stub(fn conn, "POST", %{"uuid" => ^uuid} -> sent(conn, "om-terminal") end)
    assert :ok = perform(manual, 1, 1)
    assert_receive {:feishu, "POST", _, _, %{"uuid" => ^uuid}, _}
    assert %{outcome: "succeeded", uncertain: false} = Repo.get!(Delivery, uuid)
    assert Enum.map(attempts(done), & &1.number) == Enum.to_list(1..7)
    assert_receive_nothing()
  end

  test "abandoned final PATCH cannot be retried manually or replaced by a POST", %{ingress: id} do
    rule_id = rule([id], [target("A")])
    start_card(id)
    done = route(id, :finish)
    stub(fn _conn, "PATCH", _ -> raise "simulated process failure after sending" end)

    assert_raise RuntimeError, "simulated process failure after sending", fn ->
      perform(done, 5)
    end

    assert_receive {:feishu, "PATCH", _, _, _, _}
    Repo.update!(change(Repo.get!(Oban.Job, done.job_id), state: "discarded"))

    association = Repo.get_by!(GiteaAssociation, complete_delivery_id: done.id)
    assert association.terminal_mode == "patch"
    assert %{outcome: "sending", uncertain: true} = Repo.get!(Delivery, done.id)
    assert %{instance_id: instance_id} = done
    receipt = Repo.get!(RintoPMO.EventBus.Instance, instance_id).receipt_id

    assert {:ok, %{deliveries: [%{state: "unconfirmed", uncertain: true}]}} =
             EventBus.lookup(receipt)

    assert {:error, :not_retryable} = History.retry(rule_id, done.id)
    assert_receive_nothing()
  end

  test "a revoked or changed binding cannot update or fall back", %{ingress: id} do
    target_id = target("A")
    rule_id = rule([id], [target_id])
    start_card(id)
    done = route(id, :finish)
    target = Repo.get!(Target, target_id)
    bot = Repo.get!(Bot, target.bot_id)
    Repo.update!(change(bot, binding_version: bot.binding_version + 1))
    assert {:cancel, :target_revoked} = perform(done, 1)
    assert %{outcome: "failed", reason: "target_revoked"} = Repo.get!(Delivery, done.id)
    assert {:error, :not_retryable} = History.retry(rule_id, done.id)
    assert_receive_nothing()
  end

  defp stub(answer) do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, bytes, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(bytes)

      case conn.request_path do
        "/open-apis/auth/v3/tenant_access_token/internal" ->
          Req.Test.json(conn, %{
            code: 0,
            tenant_access_token: "token-#{body["app_id"]}",
            expire: 3600
          })

        "/open-apis/im/v1/messages" <> _ ->
          auth = Plug.Conn.get_req_header(conn, "authorization")

          send(
            parent,
            {:feishu, conn.method, conn.request_path, auth, body, Jason.decode!(body["content"])}
          )

          answer.(conn, conn.method, body)
      end
    end)
  end

  defp patch_failure(conn, :rate_limit), do: rate_limit(conn)

  defp patch_failure(conn, :recalled),
    do: conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{code: 230_011})

  defp sent(conn, id), do: Req.Test.json(conn, %{code: 0, data: %{message_id: id}})

  defp rate_limit(conn),
    do:
      conn
      |> Plug.Conn.put_resp_header("retry-after", "1000")
      |> Plug.Conn.put_status(429)
      |> Req.Test.json(%{})

  defp start_card(id) do
    stub(fn conn, "POST", _ -> sent(conn, "om-original") end)
    submit(id, :start)
    assert %{success: 2} = drain()
    assert_receive {:feishu, "POST", _, _, _, _}
  end

  defp card_json(card), do: Jason.encode!(card)

  defp card_links(%{"elements" => elements}) do
    [%{"columns" => [%{"elements" => rows}]}, footer] = Enum.take(elements, -2)

    actions =
      case footer do
        %{"tag" => "action", "actions" => actions} -> actions
        %{"tag" => "note"} -> []
      end

    buttons =
      for %{"tag" => "button", "text" => %{"content" => text}, "url" => url} <- actions,
          into: %{},
          do: {text, url}

    links =
      for %{"tag" => "markdown", "content" => content} <- rows,
          [_, url] <- Regex.scan(~r/\]\((https:[^)]+)\)/, content),
          do: url

    {buttons, links}
  end

  defp inbound do
    assert {:ok, %{id: id}} = InboundWebhooks.create(%{"name" => "Gitea test"})
    id
  end

  defp target(name) do
    bot =
      Repo.insert!(%Bot{
        name: name,
        app_id: name,
        secret: "test",
        secret_plaintext: true,
        open_id: name,
        brand: "feishu",
        state: "ready",
        binding_version: 1
      })

    assert {:ok, %{id: id}} = Targets.register(%{"channel" => "feishu", "bot_id" => bot.id})
    id
  end

  defp rule(addresses, ids) do
    assert {:ok, %{id: id}} =
             Routing.create(%{
               "name" => "Gitea",
               "enabled" => true,
               "target_ids" => ids,
               "inputs" =>
                 for(
                   id <- addresses,
                   type <- [@started, @completed],
                   do: %{"source_id" => id, "type" => type}
                 )
             })

    id
  end

  defp bases(bases), do: Application.put_env(:rinto_pmo, :gitea_browser_bases, bases)

  # Rewrite a receipt to the shape the pre-RINTO-115 code stored: validated links
  # from the configured base, digest over that context, base snapshotted.
  defp as_v2(receipt_id, base) do
    receipt = Repo.get!(Receipt, receipt_id)
    context = GiteaContext.normalize(body(:start), receipt.payload, base)

    digest =
      :crypto.hash(
        :sha256,
        Jason.encode_to_iodata!([2, receipt.type, canonical(receipt.payload), canonical(context)])
      )

    Repo.update!(
      change(receipt,
        card_version: 2,
        card_context: context,
        card_browser_base: base,
        digest: digest
      )
    )

    context
  end

  defp canonical(map) when is_map(map) do
    map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {key, value} -> {key, canonical(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(value), do: value

  defp commit_sha, do: "b5088b9089a971765f9ff8a3b92b6a8ee46124ee"

  defp inbound_submit(id, body),
    do: EventBus.submit_inbound(id, [{"x-gitea-event", "workflow_run"}], body)

  defp accepted(id, body) do
    assert {:ok, %{receipt_id: receipt, duplicate: false}} = inbound_submit(id, body)
    receipt
  end

  defp submit(id, phase), do: accepted(id, body(phase))
  defp body(:start), do: @fixture |> File.read!() |> Jason.decode!()

  defp body(:finish),
    do:
      body(:start)
      |> Map.put("action", "completed")
      |> put_in(["workflow_run", "conclusion"], "success")

  defp drain, do: Oban.drain_queue(queue: :default, with_recursion: true)

  defp route(id, phase) do
    receipt = submit(id, phase)
    job = Repo.get!(Oban.Job, Repo.get!(Receipt, receipt).job_id)
    assert :ok = ProcessEvent.perform(%{job | attempt: 1})
    delivery(receipt)
  end

  defp delivery(receipt) do
    assert [delivery] = deliveries(receipt)
    delivery
  end

  defp deliveries(receipt) do
    assert {:ok, %{deliveries: deliveries}} = EventBus.lookup(receipt)
    Enum.map(deliveries, &Repo.get!(Delivery, &1.delivery_id))
  end

  defp perform(delivery, n, max_attempts \\ 5) do
    job = Repo.get!(Oban.Job, delivery.job_id)
    Deliver.perform(%{job | attempt: n, max_attempts: max_attempts})
  end

  defp attempts(d),
    do: Repo.all(from a in Attempt, where: a.delivery_id == ^d.id, order_by: a.number)

  defp assert_receive_nothing, do: refute_received({:feishu, _, _, _, _, _})
end
