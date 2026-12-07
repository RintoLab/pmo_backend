defmodule RintoPMO.RequirementEstimateConcurrencyTest do
  use ExUnit.Case, async: false

  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Estimates, Tracking}

  test "ten concurrent writers commit whole groups and the last committer wins" do
    requirement = db(fn -> insert(:requirement) end)
    parent = self()

    on_exit(fn ->
      db(fn ->
        Repo.delete!(requirement)
        Repo.delete!(requirement.project)
      end)
    end)

    tasks =
      for i <- 1..10 do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> db(fn -> replace(requirement.id, i, parent) end)
          end
        end)
      end

    for %Task{pid: pid} <- tasks do
      assert_receive {:ready, ^pid}, 5_000
    end

    Enum.each(tasks, &send(&1.pid, :go))
    assert Enum.all?(Task.await_many(tasks, 10_000), &match?({:ok, _}, &1))

    # Each notification is sent before releasing the transaction's write
    # lock, so the next writer cannot have committed or sent out of order.
    written =
      for _ <- tasks do
        assert_receive {:written, estimate}
        estimate
      end

    assert length(Enum.uniq(written)) == 10
    assert {:ok, %{estimate: current}} = db(fn -> Tracking.summary(requirement.id) end)
    assert current == List.last(written)
  end

  defp replace(id, i, parent) do
    Repo.transact(fn ->
      attrs = %{
        "optimistic" => i,
        "likely" => 2 * i,
        "pessimistic" => 4 * i,
        "difficulty" => if(rem(i, 2) == 0, do: 5, else: 3),
        "complexity" => rem(i, 5) + 1
      }

      assert {:ok, estimate} = Estimates.replace(id, attrs)
      assert %{optimistic: ^i} = estimate
      send(parent, {:written, estimate})
      {:ok, estimate}
    end)
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
