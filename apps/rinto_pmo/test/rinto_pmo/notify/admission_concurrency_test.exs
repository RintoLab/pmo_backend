defmodule RintoPMO.Notify.AdmissionConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.LegacyRelay
  alias RintoPMO.{Notify, Repo}
  alias RintoPMO.Notify.{Bot, Delivery, DispatchWorker}

  @moduletag :notify

  test "separate database transactions share deduplication and a rolling five-event limit" do
    bot_id = Ecto.UUID.generate()
    source = "backup.#{bot_id}"
    clock = start_supervised!({Agent, fn -> DateTime.utc_now() end})
    previous = Application.get_env(:rinto_pmo, Notify, [])
    Application.put_env(:rinto_pmo, Notify, clock: fn -> Agent.get(clock, & &1) end)

    db(fn ->
      Repo.insert!(%Bot{
        id: bot_id,
        app_id: "concurrency-#{bot_id}",
        name: "Concurrency fixture",
        secret: "unused",
        brand: "feishu",
        open_id: "ou-test",
        binding_version: 1,
        default: true,
        state: "ready"
      })
    end)

    on_exit(fn ->
      Application.put_env(:rinto_pmo, Notify, previous)

      db(fn ->
        delivery_ids = Repo.all(from d in Delivery, where: d.bot_id == ^bot_id, select: d.id)

        Repo.delete_all(
          from j in Oban.Job,
            where: j.worker == ^Oban.Worker.to_string(DispatchWorker),
            where: fragment("?->>'id' = ANY(?)", j.args, type(^delivery_ids, {:array, :string}))
        )

        Repo.delete_all(from d in Delivery, where: d.bot_id == ^bot_id)
        Repo.delete_all(from b in Bot, where: b.id == ^bot_id)
      end)
    end)

    payload = %{
      "source" => source,
      "event_id" => "shared",
      "category" => "backup.failed",
      "title" => "夜间备份失败",
      "body" => "归档未完成"
    }

    results = concurrently(1..10, fn _ -> LegacyRelay.submit(payload) end)
    assert [{:ok, {accepted, false}}] = Enum.filter(results, &match?({:ok, {_, false}}, &1))

    assert length(
             Enum.filter(results, &match?({:ok, {%{id: id}, true}} when id == accepted.id, &1))
           ) == 9

    assert {:error, :idempotency_conflict} =
             db(fn -> LegacyRelay.submit(%{payload | "body" => "变更"}) end)

    Agent.update(clock, &DateTime.add(&1, 60))

    results =
      concurrently(1..10, fn index ->
        attrs = %{payload | "event_id" => "different-#{index}"}
        {attrs, LegacyRelay.submit(attrs)}
      end)

    assert length(Enum.filter(results, &match?({_, {:ok, {_, false}}}, &1))) == 5

    assert [{refused, _} | _] =
             limited = Enum.filter(results, &match?({_, {:error, {:rate_limited, 60}}}, &1))

    assert length(limited) == 5

    db(fn ->
      refute Repo.exists?(
               from d in Delivery,
                 where: d.source == ^source and d.event_id == ^refused["event_id"]
             )

      assert Repo.aggregate(from(d in Delivery, where: d.source == ^source), :count) == 6
    end)

    Agent.update(clock, &DateTime.add(&1, 60))
    assert {:ok, {_, false}} = db(fn -> LegacyRelay.submit(refused) end)
  end

  defp concurrently(inputs, operation) do
    inputs
    |> Task.async_stream(fn input -> db(fn -> operation.(input) end) end, max_concurrency: 10)
    |> Enum.map(fn {:ok, value} -> value end)
  end

  defp db(operation), do: Sandbox.unboxed_run(Repo, operation)
end
