defmodule RintoPMO.Cases.LinkLockTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Cases.{Access, Case, Content, Deletion, Writes}
  alias RintoPMO.Knowledge.{Fact, FactRevision}
  alias RintoPMO.Repo

  test "a binding waiting on the knowledge row rejects a concurrently archived target" do
    Sandbox.unboxed_run(Repo, fn ->
      actor = insert(:actor)
      access = Access.web(actor)
      request = UUIDv7.generate()

      {:ok, %{"id" => id}} =
        Content.register(access, %{
          "request_id" => request,
          "title" => "Lock",
          "markdown" => "Body"
        })

      now = DateTime.utc_now()

      fact =
        Repo.insert!(%Fact{
          type: :fact,
          actor_id: actor.id,
          registered_at: now,
          registered_via: %{}
        })

      revision =
        Repo.insert!(%FactRevision{
          fact_id: fact.id,
          status: :pending,
          subject: "Candidate",
          statement: "Body",
          proposed_at: now,
          proposed_via: %{}
        })

      fact |> Ecto.Changeset.change(pending_revision_id: revision.id) |> Repo.update!()

      try do
        before = Repo.get!(Case, id)
        exercise_wait(access, id, fact.id, now)
        assert Repo.get!(Case, id).updated_at == before.updated_at
        assert {:ok, %{counts: %{facts: 0}}} = Deletion.impact(access, id, %{})
      after
        {:ok, %{impact_version: version}} = Deletion.impact(access, id, %{})
        {:ok, :deleted} = Deletion.delete(access, id, version)
        Repo.update_all(from(f in Fact, where: f.id == ^fact.id), set: [pending_revision_id: nil])
        Repo.delete!(revision)
        Repo.delete!(fact)

        Repo.delete_all(
          from r in "knowledge_requests",
            where: r.operation == "case_document_register" and r.scope == ^actor.id
        )

        Repo.delete!(actor)
      end
    end)
  end

  defp exercise_wait(access, id, fact_id, now) do
    parent = self()

    holder =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn -> hold_archive(parent, fact_id, now) end)
      end)

    assert_receive :archive_locked, 2_000

    waiter =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:waiter, pid})
          Writes.set_knowledge(access, id, :fact, fact_id, true)
        end)
      end)

    assert_receive {:waiter, pid}, 2_000

    try do
      assert waits_for_lock?(pid, System.monotonic_time(:millisecond) + 2_000)
    after
      send(holder.pid, :commit)
    end

    assert {:ok, :archive} = Task.await(holder)
    assert {:error, :case_knowledge_conflict} = Task.await(waiter)
  end

  defp hold_archive(parent, fact_id, now) do
    Repo.transact(fn ->
      Repo.update_all(from(f in Fact, where: f.id == ^fact_id),
        set: [archived_at: now, pending_revision_id: nil]
      )

      send(parent, :archive_locked)

      receive do
        :commit -> {:ok, :archive}
      after
        5_000 -> {:error, :test_timeout}
      end
    end)
  end

  defp waits_for_lock?(pid, until) do
    case Repo.query!("SELECT cardinality(pg_blocking_pids($1::int))", [pid]) do
      %{rows: [[count]]} when count > 0 -> true
      _ -> System.monotonic_time(:millisecond) < until and waits_for_lock?(pid, until)
    end
  end
end
