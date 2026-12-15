defmodule RintoPMOWeb.InboundRaceTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.{Actors, Factory, Repo}
  alias RintoPMO.EventBus.{InboundWebhook, InboundWebhooks, Instance, ProcessEvent, Receipt}
  alias RintoPMO.EventBus.{Routing, Rule, Targets}
  alias RintoPMOWeb.Endpoint

  setup context do
    {:ok, %{id: id}} = db(fn -> InboundWebhooks.create(%{"name" => "HTTP concurrency"}) end)

    on_exit(fn ->
      db(fn ->
        receipts = from(r in Receipt, where: r.inbound_webhook_id == ^id)
        jobs = Repo.all(from(r in receipts, select: r.job_id))
        Repo.delete_all(from(j in Oban.Job, where: j.id in ^jobs))

        Repo.delete_all(
          from(i in Instance, where: i.receipt_id in subquery(from(r in receipts, select: r.id)))
        )

        Repo.delete_all(receipts)
        Repo.delete_all(from(w in InboundWebhook, where: w.id == ^id))
      end)
    end)

    # Every Bandit handler owns an independent, committing connection.
    parent = self()

    plug = fn conn, _ ->
      sent = db(fn -> Endpoint.call(conn, Endpoint.init([])) end)
      if context[:discard], do: send(parent, {:sent, sent.status})
      sent
    end

    pid = start_supervised!({Bandit, ip: {127, 0, 0, 1}, port: 0, startup_log: false, plug: plug})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    %{url: "http://127.0.0.1:#{port}/webhooks/#{id}", address: id}
  end

  test "ten simultaneous HTTP submissions commit a single routing job", %{url: url, address: id} do
    replies = race(url, List.duplicate("same", 10))
    assert Enum.frequencies_by(replies, & &1.status) == %{202 => 1, 200 => 9}
    assert [receipt] = replies |> Enum.map(& &1.body["receipt_id"]) |> Enum.uniq()
    for r <- replies, do: assert(r.body["duplicate"] == (r.status == 200))

    db(fn ->
      assert [%Receipt{id: ^receipt, job_id: job_id}] =
               Repo.all(from(r in Receipt, where: r.inbound_webhook_id == ^id))

      assert [%Oban.Job{id: ^job_id} = job] =
               Repo.all(from(j in Oban.Job, where: j.args == ^%{"receipt_id" => receipt}))

      assert :ok = ProcessEvent.perform(job)
      assert :ok = ProcessEvent.perform(job)

      assert [%{result: "no_match"}] =
               Repo.all(from(i in Instance, where: i.receipt_id == ^receipt))
    end)
  end

  @tag :discard
  test "retry after losing the entire response reuses the committed receipt and job", %{
    url: url,
    address: id
  } do
    %URI{port: port, path: path} = URI.parse(url)
    body = File.read!(Path.expand("../../fixtures/agent_cleanup.json", __DIR__))
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5000)

    request = [
      "POST ",
      path,
      " HTTP/1.1\r\nHost: 127.0.0.1:",
      Integer.to_string(port),
      "\r\nContent-Type: application/json\r\nContent-Length: ",
      Integer.to_string(byte_size(body)),
      "\r\n\r\n",
      body
    ]

    :ok = :gen_tcp.send(socket, request)
    # Only the server observes 202. The client drops the socket without
    # reading a status, Location or UUID and retries the exact same bytes.
    assert_receive {:sent, 202}, 5000
    :ok = :gen_tcp.close(socket)

    assert %{status: 200, body: %{"receipt_id" => receipt, "duplicate" => true}} =
             Req.post!(url,
               body: body,
               headers: [{"content-type", "application/json"}],
               retry: false
             )

    db(fn ->
      assert [%Receipt{id: ^receipt, job_id: job}] =
               Repo.all(from(r in Receipt, where: r.inbound_webhook_id == ^id))

      assert [%Oban.Job{id: ^job}] =
               Repo.all(from(j in Oban.Job, where: j.args == ^%{"receipt_id" => receipt}))
    end)
  end

  test "a list crossing a mixed rule PUT returns the entire old or new selection", %{
    url: url,
    address: b
  } do
    api = URI.merge(url, "/api/v1/notifications") |> to_string()
    auth = {:bearer, Actors.configured_token()}
    actor = db(fn -> Factory.insert(:human_profile) end)
    on_exit(fn -> db(fn -> Repo.delete!(actor) end) end)
    {rule, target} = mixed_rule(b)
    path = api <> "/rules/" <> rule
    a = new_address(api, auth)
    assert %{status: 204} = Req.delete!(api <> "/inbound-webhooks/" <> a, auth: auth)
    new_a = new_address(api, auth)
    refute new_a == a

    on_exit(fn ->
      db(fn ->
        {:ok, :deleted} = Routing.delete(rule)
        {:ok, :deleted} = InboundWebhooks.delete(new_a)
      end)
    end)

    type = "gitea.workflow_run.completed"

    body = fn address ->
      %{
        name: "new",
        enabled: false,
        inputs: [%{source_id: b, type: type}, %{source_id: address, type: type}],
        target_ids: [target]
      }
    end

    assert %{status: 422} = Req.put!(path, auth: auth, json: body.(a))

    list = fn ->
      assert %{status: 200, body: %{"rules" => rows}} = Req.get!(api <> "/rules", auth: auth)
      Enum.find(rows, &(&1["id"] == rule))
    end

    old = list.()

    assert %{
             "name" => "old",
             "enabled" => true,
             "retired_inputs" => [%{"source_id" => nil, "type" => ^type}],
             "target_ids" => [^target]
           } = old

    assert Enum.map(old["inputs"], & &1["source_id"]) == [nil, b]

    # Pause immediately after the SELECT that read the parent. A separate
    # preload would now see replacement rows paired with the old parent.
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        Repo.config()[:telemetry_prefix] ++ [:query],
        &__MODULE__.after_read/4,
        {self(), ref}
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    reader = Task.async(list)
    assert_receive {^ref, handler}, 5000
    :ok = :telemetry.detach(ref)
    assert %{status: 200} = Req.put!(path, auth: auth, json: body.(new_a))
    send(handler, ref)
    assert Task.await(reader) == old

    assert %{
             "name" => "new",
             "enabled" => false,
             "retired_inputs" => [],
             "inputs" => inputs,
             "target_ids" => [^target]
           } = list.()

    assert Enum.sort(Enum.map(inputs, & &1["source_id"])) == Enum.sort([b, new_a])
  end

  def after_read(_, _, %{source: "notification_rules"}, {parent, ref}) do
    send(parent, {ref, self()})

    receive do
      ^ref -> :ok
    after
      10_000 -> :timeout
    end
  end

  def after_read(_, _, _, _), do: :ok

  defp new_address(api, auth) do
    assert %{status: 201, body: %{"id" => id}} =
             Req.post!(api <> "/inbound-webhooks", auth: auth, json: %{name: "same name"})

    id
  end

  defp mixed_rule(b) do
    {:ok, %{id: target}} =
      db(fn ->
        Targets.register(%{
          "channel" => "webhook",
          "name" => "Race",
          "destination_url" => "http://localhost/probe"
        })
      end)

    on_exit(fn -> db(fn -> Targets.delete(target) end) end)
    type = "gitea.workflow_run.completed"

    {:ok, %{id: id}} =
      db(fn ->
        Routing.create(%{
          "name" => "old",
          "enabled" => true,
          "inputs" => [%{"source_id" => b, "type" => type}],
          "target_ids" => [target]
        })
      end)

    db(fn ->
      Repo.insert!(%Rule{
        rule_id: id,
        source: "external/gitea",
        type: type,
        target_id: target,
        enabled: false
      })
    end)

    {id, target}
  end

  test "same ID with competing bodies never overwrites the winner", %{url: url} do
    results = race(url, ["one", "two"])
    assert [202, 409] = Enum.sort(Enum.map(results, & &1.status))
    [winner, loser] = Enum.sort_by(results, & &1.status)
    assert loser.body["error"]["code"] == "idempotency_conflict"
    title = if hd(results).status == 202, do: "one", else: "two"

    assert db(fn ->
             Repo.get!(Receipt, winner.body["receipt_id"]).payload["card"]["header"]["title"][
               "content"
             ]
           end) == title
  end

  defp race(url, titles) do
    parent = self()
    key = Ecto.UUID.generate()

    tasks =
      for title <- titles do
        Task.async(fn ->
          event = %{
            source: "multica",
            type: "agent.notification",
            event_id: key,
            payload: %{
              card: %{schema: "2.0", header: %{title: %{tag: "plain_text", content: title}}}
            }
          }

          send(parent, :ready)
          assert_receive :go, 5_000
          Req.post!(url, json: event, retry: false)
        end)
      end

    for _ <- tasks, do: assert_receive(:ready, 5_000)
    for t <- tasks, do: send(t.pid, :go)
    Task.await_many(tasks, 15_000)
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
