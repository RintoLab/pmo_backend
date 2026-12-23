defmodule RintoPMO.Cases.LinkLockTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Cases.{Access, Case, Content, Deletion, Reads, Writes}
  alias RintoPMO.Documents.{Document, DocumentRevision, RevisionEvent}
  alias RintoPMO.Knowledge.{Fact, FactRevision, Facts, Manuscripts}
  alias RintoPMO.MCPCredentials.Credential
  alias RintoPMO.Repo

  defp issue_credential!(manager, actor_id, keys) do
    token = "pmo_mcp_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    Repo.insert!(%Credential{
      actor_id: actor_id,
      issued_by_id: manager.id,
      digest: :crypto.hash(:sha256, token),
      capability_keys: Enum.sort(keys)
    })
  end

  test "a binding waiting on the knowledge row rejects a concurrently archived target" do
    Sandbox.unboxed_run(Repo, fn ->
      actor = insert(:actor)
      agent = insert(:multica_agent)
      access = Access.web(actor)
      request = UUIDv7.generate()

      {:ok, %{"id" => id}} =
        Content.register(access, %{
          "request_id" => request,
          "title" => "Lock",
          "markdown" => "Body"
        })

      credential = issue_credential!(actor, agent.id, ["tool:fact-register"])
      caller = {:mcp, agent.id, credential.id, MapSet.new(["tool:fact-register"])}

      try do
        {:ok, %{"id" => fact_id, "revision_id" => revision_id}} =
          Manuscripts.register(caller, :fact, %{
            "title" => "Candidate",
            "markdown" => "Dedicated candidate body",
            "request_id" => UUIDv7.generate()
          })

        fact = Repo.get!(Fact, fact_id)
        now = DateTime.utc_now()

        try do
          before = Repo.get!(Case, id)
          exercise_wait(access, id, fact.id, now)
          assert Repo.get!(Case, id).updated_at == before.updated_at
          assert {:ok, %{counts: %{facts: 0}}} = Deletion.impact(access, id, %{})
        after
          cleanup_dedicated_fact(fact.id, fact.document_id, [revision_id])
        end
      after
        {:ok, %{impact_version: version}} = Deletion.impact(access, id, %{})
        {:ok, :deleted} = Deletion.delete(access, id, version)
        cleanup_actors(credential.id, actor, agent)
      end
    end)
  end

  test "a binding waiting on a Fact row serializes cleanly with a concurrent Manuscripts.propose" do
    Sandbox.unboxed_run(Repo, fn ->
      actor = insert(:actor)
      agent = insert(:multica_agent)
      access = Access.web(actor)

      {:ok, %{"id" => id}} =
        Content.register(access, %{
          "request_id" => UUIDv7.generate(),
          "title" => "Lock propose",
          "markdown" => "Body"
        })

      keys = ~w(tool:fact-register tool:fact-propose_correction tool:fact-show)
      credential = issue_credential!(actor, agent.id, keys)
      caller = {:mcp, agent.id, credential.id, MapSet.new(keys)}

      try do
        {:ok, %{"id" => fact_id, "revision_id" => rev_a}} =
          Manuscripts.register(caller, :fact, %{
            "title" => "Confirmed A",
            "markdown" => "Body A",
            "request_id" => UUIDv7.generate()
          })

        assert {:ok, _} =
                 Facts.confirm(
                   %{id: fact_id, revision_id: rev_a, expected_current_revision_id: nil},
                   %{actor_id: actor.id, channel: "web"}
                 )

        fact = Repo.get!(Fact, fact_id)

        try do
          parent = self()

          holder =
            Task.async(fn ->
              Sandbox.unboxed_run(Repo, fn ->
                Repo.transact(fn ->
                  _ = Repo.one!(from f in Fact, where: f.id == ^fact_id, lock: "FOR UPDATE")
                  send(parent, :fact_locked)

                  receive do
                    :propose ->
                      Manuscripts.propose(caller, :fact, fact_id, %{
                        "base_revision_id" => rev_a,
                        "expected_pending_revision_id" => nil,
                        "title" => "Pending B",
                        "markdown" => "Body B",
                        "request_id" => UUIDv7.generate()
                      })
                  after
                    5_000 -> {:error, :test_timeout}
                  end
                end)
              end)
            end)

          assert_receive :fact_locked, 2_000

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
            send(holder.pid, :propose)
          end

          assert {:ok, %{"revision_id" => rev_b}} = Task.await(holder)
          assert {:ok, %{changed: true}} = Task.await(waiter)

          # Binding succeeds and Case reads the confirmed revision A (never pending B).
          assert {:ok, %{facts: [%{id: ^fact_id, revision_id: ^rev_a, title: "Confirmed A"}]}} =
                   Reads.show(access, id)

          assert Repo.get!(Fact, fact_id).pending_revision_id == rev_b
        after
          all_rev_ids =
            Repo.all(from r in FactRevision, where: r.fact_id == ^fact_id, select: r.id)

          {:ok, %{impact_version: version}} = Deletion.impact(access, id, %{})
          {:ok, :deleted} = Deletion.delete(access, id, version)
          cleanup_dedicated_fact(fact.id, fact.document_id, all_rev_ids)
        end
      after
        if Repo.get(Case, id) do
          {:ok, %{impact_version: version}} = Deletion.impact(access, id, %{})
          {:ok, :deleted} = Deletion.delete(access, id, version)
        end

        cleanup_actors(credential.id, actor, agent)
      end
    end)
  end

  defp cleanup_actors(credential_id, actor, agent) do
    ids = [Ecto.UUID.dump!(actor.id), Ecto.UUID.dump!(agent.id)]

    Repo.delete_all(from c in "knowledge_changes", where: c.operator_id in ^ids)

    Repo.delete_all(
      from r in "knowledge_requests",
        where: r.scope in ^[actor.id, "library"] or like(r.scope, "library_record:%")
    )

    Repo.delete_all(from c in "mcp_credentials", where: c.id == ^Ecto.UUID.dump!(credential_id))

    Repo.delete!(agent)
    Repo.delete!(actor)
  end

  defp cleanup_dedicated_fact(fact_id, document_id, revision_ids) do
    receipt_ids =
      Repo.all(
        from r in "bus_receipts",
          where: r.type in ~w(fact.revision_proposed fact.revision_decided),
          select: r.id
      )

    if receipt_ids != [] do
      receipt_strings = Enum.map(receipt_ids, &Ecto.UUID.load!/1)

      Repo.delete_all(
        from j in Oban.Job,
          where:
            j.worker == "RintoPMO.EventBus.ProcessEvent" and
              fragment("?->>'receipt_id' = ANY(?)", j.args, ^receipt_strings)
      )

      instance_ids =
        Repo.all(from i in "bus_instances", where: i.receipt_id in ^receipt_ids, select: i.id)

      if instance_ids != [] do
        Repo.delete_all(from c in "bus_approval_cards", where: c.instance_id in ^instance_ids)
        Repo.delete_all(from d in "bus_deliveries", where: d.instance_id in ^instance_ids)
        Repo.delete_all(from i in "bus_instances", where: i.id in ^instance_ids)
      end

      Repo.delete_all(from r in "bus_receipts", where: r.id in ^receipt_ids)
    end

    Repo.delete_all(
      from c in "knowledge_changes", where: c.resource_id == ^Ecto.UUID.dump!(fact_id)
    )

    Repo.update_all(from(f in Fact, where: f.id == ^fact_id),
      set: [pending_revision_id: nil, current_revision_id: nil]
    )

    Repo.update_all(from(r in FactRevision, where: r.fact_id == ^fact_id),
      set: [base_revision_id: nil]
    )

    Repo.delete_all(from r in FactRevision, where: r.id in ^revision_ids)
    Repo.delete_all(from f in Fact, where: f.id == ^fact_id)

    if document_id do
      doc_rev_ids =
        Repo.all(from r in DocumentRevision, where: r.document_id == ^document_id, select: r.id)

      if doc_rev_ids != [] do
        doc_rev_uuids = Enum.map(doc_rev_ids, &Ecto.UUID.dump!/1)

        Repo.delete_all(
          from j in Oban.Job,
            where:
              j.worker == "RintoPMO.Documents.ChunkIndexWorker" and
                fragment("?->>'revision_id' = ANY(?)", j.args, ^doc_rev_ids)
        )

        Repo.delete_all(from c in "document_chunks", where: c.revision_id in ^doc_rev_uuids)

        Repo.delete_all(
          from s in "document_chunk_indexes", where: s.revision_id in ^doc_rev_uuids
        )

        Repo.delete_all(from e in RevisionEvent, where: e.revision_id in ^doc_rev_ids)
        Repo.delete_all(from b in "document_blocks", where: b.revision_id in ^doc_rev_uuids)
      end

      doc_revs =
        Repo.all(
          from r in DocumentRevision,
            where: r.document_id == ^document_id,
            order_by: [desc: r.id]
        )

      for rev <- doc_revs do
        Repo.delete!(rev)
      end

      Repo.delete_all(from d in Document, where: d.id == ^document_id)
    end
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
