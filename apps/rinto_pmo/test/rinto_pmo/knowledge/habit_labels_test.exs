defmodule RintoPMO.Knowledge.HabitLabelsTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Knowledge.{Habit, HabitLabels, Label, Labels, Skill}
  alias RintoPMO.Repo

  test "cleanup retains a label bound by a transaction it had to wait for" do
    habit_id = UUIDv7.generate()
    label_id = UUIDv7.generate()
    actor_id = UUIDv7.generate()

    # Exercise two real transactions; a shared sandbox connection can't reproduce this race.
    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from h in Habit, where: h.id == ^habit_id)
        Repo.delete_all(from a in Actor, where: a.id == ^actor_id)
        Repo.delete_all(from l in Label, where: l.id == ^label_id)
      end)
    end)

    Sandbox.unboxed_run(Repo, fn ->
      insert(:multica_agent, id: actor_id)

      Repo.insert!(%Habit{
        id: habit_id,
        actor_id: actor_id,
        body: "Keep the label while its binding commits.",
        registered_at: DateTime.utc_now(),
        registered_via: %{}
      })

      Repo.insert!(%Label{id: label_id, name: "race", value: label_id})
    end)

    parent = self()

    assert {:ok, cleanup} =
             Sandbox.unboxed_run(Repo, fn ->
               Repo.transact(fn ->
                 assert {:ok, %{id: ^label_id}} = HabitLabels.bind(habit_id, {:id, label_id})

                 cleanup = Task.async(fn -> clean_on_another_connection(parent) end)
                 assert_receive {:cleaner_backend, pid}, 2_000
                 assert await_blocked_cleaner(pid, System.monotonic_time(:millisecond) + 2_000)
                 {:ok, cleanup}
               end)
             end)

    assert {:ok, %{execute: true, labels: deleted}} = Task.await(cleanup)
    refute Enum.any?(deleted, &(&1.id == label_id))

    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, [%{id: ^label_id}]} = HabitLabels.list_for_habit(habit_id)
    end)
  end

  test "cleanup rechecks a skill binding committed while it waited for the catalogue row" do
    skill_id = UUIDv7.generate()
    label_id = UUIDv7.generate()
    actor_id = UUIDv7.generate()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from s in Skill, where: s.id == ^skill_id)
        Repo.delete_all(from a in Actor, where: a.id == ^actor_id)
        Repo.delete_all(from l in Label, where: l.id == ^label_id)
      end)
    end)

    Sandbox.unboxed_run(Repo, fn ->
      insert(:multica_agent, id: actor_id)

      Repo.insert!(%Skill{
        id: skill_id,
        actor_id: actor_id,
        name: "Skill binding race",
        body: "Avoid losing a concurrent label binding.",
        artifact_ref: "local-test/skill/#{skill_id}",
        recorded_at: DateTime.utc_now(),
        recorded_via: %{}
      })

      Repo.insert!(%Label{id: label_id, name: "race", value: label_id})
    end)

    parent = self()

    assert {:ok, cleanup} =
             Sandbox.unboxed_run(Repo, fn ->
               Repo.transact(fn ->
                 assert {:ok, %{id: ^label_id}} =
                          Labels.bind(:skill, skill_id, {:pair, "race", label_id})

                 cleanup = Task.async(fn -> clean_on_another_connection(parent) end)
                 assert_receive {:cleaner_backend, pid}, 2_000
                 assert await_blocked_cleaner(pid, System.monotonic_time(:millisecond) + 2_000)
                 {:ok, cleanup}
               end)
             end)

    assert {:ok, %{execute: true, labels: deleted}} = Task.await(cleanup)
    refute Enum.any?(deleted, &(&1.id == label_id))

    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, [%{id: ^label_id}]} = Labels.list_for(:skill, skill_id)
    end)
  end

  defp clean_on_another_connection(parent) do
    Sandbox.unboxed_run(Repo, fn ->
      %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
      send(parent, {:cleaner_backend, pid})
      HabitLabels.cleanup(true)
    end)
  end

  defp await_blocked_cleaner(pid, deadline) do
    case Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]) do
      %{rows: [[true]]} -> true
      _ -> System.monotonic_time(:millisecond) < deadline and await_blocked_cleaner(pid, deadline)
    end
  end
end
