defmodule RintoPMO.RequirementSchedulingConcurrencyTest do
  use ExUnit.Case, async: false

  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Estimates, Scheduling}

  test "independent transactions dragging a parent and its leaf commit one addition total" do
    {root, leaf} =
      db(fn ->
        root = insert(:requirement)
        leaf = insert(:requirement, parent_id: root.id, project: root.project)

        assert {:ok, _} =
                 Estimates.replace(leaf.id, %{
                   "optimistic" => 65,
                   "likely" => 65,
                   "pessimistic" => 65,
                   "complexity" => 1,
                   "difficulty" => 1
                 })

        {root, leaf}
      end)

    on_exit(fn ->
      db(fn ->
        Repo.delete!(leaf)
        Repo.delete!(root)
        Repo.delete!(root.project)
      end)
    end)

    caller = self()
    commands = [{root.id, "2026-10-16"}, {leaf.id, "2026-10-19"}, {leaf.id, "2026-10-20"}]

    tasks =
      for {id, day} <- commands do
        Task.async(fn ->
          send(caller, {:ready, self()})

          receive do
            :start -> db(fn -> Scheduling.request(id, %{"planned_start_on" => day}) end)
          end
        end)
      end

    for %Task{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    Enum.each(tasks, &send(&1.pid, :start))
    results = Enum.map(Task.await_many(tasks, 10_000), fn {:ok, result} -> result end)
    leaf_id = leaf.id

    assert [%{requirement_id: ^leaf_id, planned_start_on: day}] =
             Enum.flat_map(results, & &1.added)

    assert Enum.sum_by(results, & &1.skipped_count) == 2
    assert db(fn -> Repo.reload!(leaf).planned_start_on end) == day

    assert %{^leaf_id => [%{minutes: 65}]} =
             db(fn -> Scheduling.by_requirement(~D[2026-10-16], ~D[2026-10-20]) end)
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
