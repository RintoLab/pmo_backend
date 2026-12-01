defmodule RintoPMO.EventBusConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.{EventBus, Repo}
  alias RintoPMO.EventBus.Receipt

  test "separate database transactions racing on one key enqueue exactly once" do
    key = Ecto.UUID.generate()
    query = from r in Receipt, where: r.source == "pmo" and r.event_id == ^key

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        ids = Repo.all(from r in query, select: r.job_id)
        Repo.delete_all(from j in Oban.Job, where: j.id in ^ids)
        Repo.delete_all(query)
      end)
    end)

    replies =
      1..10
      |> Task.async_stream(
        fn _ -> Sandbox.unboxed_run(Repo, fn -> EventBus.project_created(key) end) end,
        max_concurrency: 10
      )
      |> Enum.map(fn {:ok, {:ok, ack}} -> ack end)

    assert [%{receipt_id: id}] = Enum.reject(replies, & &1.duplicate)
    assert Enum.count(replies, &(&1.receipt_id == id and &1.duplicate)) == 9

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.aggregate(query, :count) == 1

      assert Repo.aggregate(from(j in Oban.Job, where: j.args == ^%{"receipt_id" => id}), :count) ==
               1
    end)
  end
end
