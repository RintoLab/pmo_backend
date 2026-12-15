defmodule RintoPMOWeb.InboundRaceTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.EventBus.{InboundWebhook, InboundWebhooks, Instance, ProcessEvent, Receipt}
  alias RintoPMO.Repo
  alias RintoPMOWeb.Endpoint

  setup do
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
    plug = fn conn, _ -> db(fn -> Endpoint.call(conn, Endpoint.init([])) end) end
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
