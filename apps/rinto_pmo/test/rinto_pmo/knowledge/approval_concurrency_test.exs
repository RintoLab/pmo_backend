defmodule RintoPMO.Knowledge.ApprovalConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Change, Habit, Habits}
  alias RintoPMO.Repo

  test "two independent DB transactions approve the same generation only once" do
    {agent, habit} =
      db(fn ->
        agent = insert(:multica_agent)

        {agent,
         Repo.insert!(%Habit{
           actor_id: agent.id,
           body: "One candidate",
           registered_at: DateTime.utc_now(),
           registered_via: %{}
         })}
      end)

    receipts = from(r in Receipt, where: fragment("?->>'resource_id' = ?", r.payload, ^habit.id))

    on_exit(fn ->
      db(fn ->
        jobs = Repo.all(from r in receipts, select: r.job_id)
        Repo.delete_all(receipts)
        Repo.delete_all(from j in Oban.Job, where: j.id in ^jobs)
        resource_id = Ecto.UUID.dump!(habit.id)
        Repo.delete_all(from c in "knowledge_changes", where: c.resource_id == ^resource_id)
        Repo.delete!(habit)
        Repo.delete!(agent)
      end)
    end)

    approval = %{id: habit.id, expected_content_seq: 1}

    results =
      ["mcp", "http_api"]
      |> Task.async_stream(fn channel ->
        db(fn -> Habits.confirm(approval, %{actor_id: agent.id, channel: channel}) end)
      end)
      |> Enum.map(fn {:ok, {:ok, result}} -> result end)

    assert [
             %{status: "already_confirmed", confirmed_at: at},
             %{status: "confirmed", confirmed_at: at}
           ] =
             Enum.sort_by(results, & &1.status)

    db(fn ->
      assert [%{type: "habit.updated", payload: %{"change" => "confirmed"}, job_id: job}] =
               Repo.all(receipts)

      assert Repo.get!(Oban.Job, job)
      assert [%{action: "confirmed", operator_id: id}] = Change.list(:habit, habit.id)
      assert id == agent.id
    end)
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
