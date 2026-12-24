defmodule RintoPMO.Knowledge.FactV2Test do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.AIMock
  alias RintoPMO.Documents.{Chunk, ChunkIndex, ChunkIndexState, ChunkIndexWorker}
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Fact, FactRevision, Facts, Labels}
  alias RintoPMO.LegacyKnowledgeFixture

  setup do
    %{a: audit(), b: audit()}
  end

  test "registration refuses new missing attachments in all four snapshot fields", %{a: a} do
    uri = "rinto://attachment/#{UUIDv7.generate()}"
    input = %{subject: "Subject", statement: "A", request_id: "guarded-register"}

    for field <- [:subject, :applies_to, :statement, :evidence] do
      assert {:error, :validation_error, %{attachments: _}} =
               LegacyKnowledgeFixture.register(
                 Facts,
                 Map.put(input, field, "[missing evidence](#{uri})"),
                 a
               )
    end

    assert Repo.aggregate(Fact, :count) == 0
    assert {:ok, _} = LegacyKnowledgeFixture.register(Facts, input, a)
  end

  test "ordinary views contain only confirmed snapshots; markdown and labels are full-only", %{
    a: audit
  } do
    {id, r1} = register(audit, %{evidence: "Basis", applies_to: "v1"})
    assert {:ok, []} = Facts.list()
    assert {:error, :not_found} = Facts.show(%{id: id})

    assert {:ok,
            %{
              current_revision_id: nil,
              revisions: [%{revision_id: ^r1, classification: "current_pending"}]
            }} =
             Facts.show(%{id: id, include_revisions: true})

    assert {:ok, [%{revision_id: ^r1, classification: "current_pending"}]} =
             Facts.list_candidates()

    assert {:ok, _} = confirm(id, r1, nil, audit)

    assert {:ok,
            [
              %{
                revision_id: ^r1,
                title: "Subject",
                content_source: :dedicated,
                summary: "A\nv1\nBasis"
              } = essential
            ]} =
             Facts.list()

    refute Map.has_key?(essential, :markdown)
    assert {:ok, ^essential} = Facts.show(%{id: id})

    assert {:ok, %{title: "Subject", markdown: "A\n\nv1\n\nBasis", labels: []}} =
             Facts.show(%{id: id, view: "full"})

    r2 = correction(id, r1, "evidence-only", %{evidence: "Additional support"}, audit)
    assert {:ok, ^essential} = Facts.show(%{id: id})

    assert {:ok, %{reviewed_at: at, status: "rejected", current_revision_id: ^r1}} =
             reject(id, r2, audit)

    assert {:ok, %{reviewed_at: ^at, status: "rejected"}} = reject(id, r2, audit)
    assert {:ok, []} = Facts.list_candidates()

    assert {:ok, [%{revision_id: ^r2, status: "rejected"}]} =
             Facts.list_candidates(%{status: "rejected"})

    r3 =
      correction(
        id,
        r1,
        "full-snapshot",
        %{subject: "Changed subject", applies_to: nil, evidence: nil, statement: "New assertion"},
        audit
      )

    assert {:ok, _} = confirm(id, r3, r1, audit)

    assert {:ok,
            %{
              revision_id: ^r3,
              title: "Changed subject",
              markdown: "New assertion",
              revisions: [
                %{revision_id: ^r3, classification: "current_confirmed"},
                %{revision_id: ^r2, classification: "rejected", status: "rejected"},
                %{
                  revision_id: ^r1,
                  classification: "historical_confirmed",
                  title: "Subject",
                  markdown: "A\n\nv1\n\nBasis"
                }
              ]
            }} =
             Facts.show(%{id: id, view: "full", include_revisions: true})

    assert {:ok, %{classification: "historical_confirmed"}} =
             Facts.approval(%{id: id, revision_id: r1})

    assert {:error, :validation_error, _} = Facts.list(%{include_revisions: true})
    assert {:error, :validation_error, _} = Facts.list_candidates(%{status: "confirmed"})
  end

  test "cross-agent replacement is not a rejection, and replay cannot restore it", %{a: a, b: b} do
    {id, r1} = register(a)
    assert {:ok, _} = confirm(id, r1, nil, a)
    r2 = correction(id, r1, "agent-a", %{statement: "B"}, a)
    r3 = correction(id, r1, "agent-b", %{statement: "A′"}, b)

    assert {:ok, [%{revision_id: ^r3}]} = Facts.list_candidates()

    assert {:ok,
            %{
              classification: "superseded",
              status: "pending",
              reviewable: false,
              reviewed_at: nil
            }} =
             Facts.approval(%{id: id, revision_id: r2})

    for result <- [confirm(id, r2, r1, a), reject(id, r2, b)] do
      assert {:error,
              {:fact_revision_conflict,
               %{classification: "superseded", current_revision_id: ^r1, pending_revision_id: ^r3}}} =
               result
    end

    assert {:ok, %{current_revision_id: ^r1, pending_revision_id: nil}} = reject(id, r3, b)
    assert {:ok, []} = Facts.list_candidates()
    assert ^r2 = correction(id, r1, "agent-a", %{statement: "B"}, a)

    assert {:error, :request_id_conflict} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{id: id, base_revision_id: r1, request_id: "agent-a", statement: "C"},
               a
             )

    assert {:ok, %{"status" => "unchanged", "revision_id" => ^r1}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{id: id, base_revision_id: r1, request_id: "no-change"},
               a
             )

    assert {:ok, []} = Facts.list_candidates()

    assert [%{"revision_id" => ^r3, "pending_revision_id" => nil}] =
             change_payloads(id, "rejected")

    assert [^r2, ^r3] = Enum.map(change_payloads(id, "corrected"), & &1["pending_revision_id"])
    assert Repo.get!(FactRevision, r2).status == :pending
  end

  test "first rejection permits a new full candidate on the same fact with no confirmed base", %{
    a: a,
    b: b
  } do
    {id, first} = register(a, %{evidence: "Old evidence", applies_to: "Old condition"})

    input = %{
      id: id,
      base_revision_id: nil,
      request_id: "resubmit",
      subject: "New subject",
      statement: "New assertion"
    }

    assert {:error, {:fact_revision_conflict, %{pending_revision_id: ^first}}} =
             LegacyKnowledgeFixture.propose(Facts, input, a)

    assert {:ok, %{reviewed_at: rejected_at}} = reject(id, first, b)

    assert {:error, :validation_error, %{subject: [_]}} =
             LegacyKnowledgeFixture.propose(Facts, Map.delete(input, :subject), a)

    assert {:error, {:fact_revision_conflict, %{current_revision_id: nil}}} =
             LegacyKnowledgeFixture.propose(Facts, %{input | base_revision_id: first}, a)

    missing = "rinto://attachment/#{UUIDv7.generate()}"

    assert {:error, :validation_error, %{attachments: _}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               Map.put(input, :evidence, "[missing](#{missing})"),
               a
             )

    assert {:ok, []} = Facts.list_candidates()
    assert [] = change_payloads(id, "corrected")
    assert {:ok, %{"revision_id" => second}} = LegacyKnowledgeFixture.propose(Facts, input, a)
    assert second != first

    assert {:ok,
            [
              %{
                fact_id: ^id,
                revision_id: ^second,
                base_revision_id: nil,
                current_revision_id: nil,
                reviewable: true
              }
            ]} = Facts.list_candidates()

    assert {:ok, [%{revision_id: ^first, reviewed_at: ^rejected_at, status: "rejected"}]} =
             Facts.list_candidates(%{status: "rejected"})

    assert {:error, :not_found} = Facts.show(%{id: id})

    assert {:ok, %{"revision_id" => ^second, "status" => "unchanged"}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{input | request_id: "duplicate-live-snapshot"},
               b
             )

    assert {:error, {:fact_revision_conflict, %{classification: "rejected"}}} =
             confirm(id, first, nil, b)

    assert {:ok, %{current_revision_id: ^second}} = confirm(id, second, nil, b)
    assert {:ok, %{"revision_id" => ^second}} = LegacyKnowledgeFixture.propose(Facts, input, a)

    assert {:error, :request_id_conflict} =
             LegacyKnowledgeFixture.propose(Facts, %{input | statement: "Different"}, a)

    assert {:error, {:fact_revision_conflict, %{current_revision_id: ^second}}} =
             LegacyKnowledgeFixture.propose(Facts, %{input | request_id: "no-longer-null"}, a)

    assert {:ok, %{fact_id: ^id, revision_id: ^second}} = Facts.show(%{id: id})
    assert {:ok, []} = Facts.list_candidates()

    assert [
             %{
               "revision_id" => ^second,
               "pending_revision_id" => ^second,
               "base_revision_id" => nil,
               "confirmation" => %{
                 "revision_id" => ^second,
                 "expected_current_revision_id" => nil
               }
             }
           ] = change_payloads(id, "corrected")

    assert_enqueued_embedding(second)
  end

  test "request exploration, confirm, and submit a durable idempotent follow-up", %{a: a, b: b} do
    {id, r1} = register(a)
    input = %{id: id, revision_id: r1, request_id: "research", question: "Can we verify A?"}

    assert {:ok, %{"exploration_request_id" => req} = first} = Facts.request_exploration(input, b)
    assert {:ok, ^first} = Facts.request_exploration(input, b)
    assert {:ok, %{current_revision_id: ^r1}} = confirm(id, r1, nil, b)
    assert {:ok, ^first} = Facts.request_exploration(input, b)

    result = %{exploration_request_id: req, evidence: "Source located"}

    assert {:ok, %{"revision_id" => r2}} =
             LegacyKnowledgeFixture.complete_exploration(Facts, result, a)

    assert {:ok, %{"revision_id" => ^r2}} =
             LegacyKnowledgeFixture.complete_exploration(Facts, result, a)

    assert {:error, :request_id_conflict} =
             LegacyKnowledgeFixture.complete_exploration(Facts, %{result | evidence: "Other"}, a)

    assert {:ok, %{revision_id: ^r1}} = Facts.show(%{id: id})

    assert {:ok,
            [
              %{
                revision_id: ^r2,
                base_revision_id: ^r1,
                reviewable: true
              }
            ]} = Facts.list_candidates()

    assert [
             %{
               "exploration_request_id" => ^req,
               "revision_id" => ^r1,
               "current_revision_id" => nil,
               "pending_revision_id" => ^r1
             }
           ] =
             change_payloads(id, "exploration_requested")

    assert [
             %{
               "exploration_request_id" => ^req,
               "current_revision_id" => ^r1,
               "pending_revision_id" => ^r2
             }
           ] = change_payloads(id, "corrected")

    assert_enqueued_embedding(r1)
    assert_enqueued_embedding(r2)

    second_input = %{input | request_id: "other", revision_id: r2}
    assert {:ok, %{"exploration_request_id" => req2}} = Facts.request_exploration(second_input, b)
    assert {:ok, _} = reject(id, r2, a)

    assert {:error, {:fact_revision_conflict, %{classification: "rejected"}}} =
             LegacyKnowledgeFixture.complete_exploration(
               Facts,
               %{result | exploration_request_id: req2},
               a
             )

    assert {:ok, []} = Facts.list_candidates()
  end

  test "exploration completion replaces its still-pending target without moving the confirmed pointer",
       %{a: a, b: b} do
    {id, base} = register(a)
    assert {:ok, _} = confirm(id, base, nil, a)

    target =
      correction(
        id,
        base,
        "target",
        %{subject: "Candidate subject", statement: "Candidate statement"},
        b
      )

    exploration = %{
      id: id,
      revision_id: target,
      request_id: "investigate",
      question: "Is the candidate supported?"
    }

    assert {:ok, %{"exploration_request_id" => request}} =
             Facts.request_exploration(exploration, a)

    attrs = %{exploration_request_id: request, evidence: "Research evidence"}
    missing = "rinto://attachment/#{UUIDv7.generate()}"

    assert {:error, :validation_error, %{attachments: _}} =
             LegacyKnowledgeFixture.complete_exploration(
               Facts,
               %{attrs | evidence: "[missing](#{missing})"},
               b
             )

    assert {:ok, [%{revision_id: ^target}]} = Facts.list_candidates()
    assert [%{"revision_id" => ^target}] = change_payloads(id, "corrected")

    assert {:ok, %{"revision_id" => revised}} =
             LegacyKnowledgeFixture.complete_exploration(Facts, attrs, b)

    assert {:ok, %{"revision_id" => ^revised}} =
             LegacyKnowledgeFixture.complete_exploration(Facts, attrs, b)

    assert {:error, :request_id_conflict} =
             LegacyKnowledgeFixture.complete_exploration(
               Facts,
               %{attrs | evidence: "Different"},
               b
             )

    assert {:ok, %{revision_id: ^base, title: "Subject"}} = Facts.show(%{id: id})

    assert {:ok,
            [
              %{
                revision_id: ^revised,
                base_revision_id: ^base,
                current_revision_id: ^base,
                reviewable: true
              }
            ]} = Facts.list_candidates()

    assert {:ok, %{classification: "superseded", status: "pending", reviewed_at: nil}} =
             Facts.approval(%{id: id, revision_id: target})

    assert {:error, {:fact_revision_conflict, %{pending_revision_id: ^revised}}} =
             confirm(id, target, base, a)

    assert [
             %{"revision_id" => ^target},
             %{
               "revision_id" => ^revised,
               "pending_revision_id" => ^revised,
               "exploration_request_id" => ^request
             }
           ] = change_payloads(id, "corrected")

    assert_enqueued_embedding(revised)
  end

  test "a superseded exploration cannot replace the latest candidate", %{a: a, b: b} do
    {id, base} = register(a)
    assert {:ok, _} = confirm(id, base, nil, a)
    previous = correction(id, base, "previous", %{statement: "Previous"}, a)

    assert {:ok, %{"exploration_request_id" => request}} =
             Facts.request_exploration(
               %{id: id, revision_id: previous, request_id: "explore-old", question: "Research"},
               b
             )

    latest = correction(id, base, "latest", %{statement: "Latest"}, b)

    assert {:error,
            {:fact_revision_conflict,
             %{classification: "superseded", pending_revision_id: ^latest}}} =
             LegacyKnowledgeFixture.complete_exploration(
               Facts,
               %{exploration_request_id: request, evidence: "Late result"},
               a
             )

    assert {:ok, _} = confirm(id, latest, base, b)

    assert {:error,
            {:fact_revision_conflict, %{current_revision_id: ^latest, pending_revision_id: nil}}} =
             LegacyKnowledgeFixture.complete_exploration(
               Facts,
               %{exploration_request_id: request, evidence: "Late result"},
               a
             )

    assert length(change_payloads(id, "corrected")) == 2
  end

  test "a rollback rolls back the candidate, index job, and durable receipt together", %{a: a} do
    assert {:error, {id, rev}} =
             Repo.transact(fn ->
               {id, rev} = register(a)
               assert_enqueued_embedding(rev)
               assert [%{"revision_id" => ^rev}] = change_payloads(id, "created")
               {:error, {id, rev}}
             end)

    refute Repo.get(FactRevision, rev)
    assert [] = change_payloads(id, "created")
    refute Repo.exists?(embedding_jobs(rev))
    refute match?({^id, ^rev}, register(a))
  end

  test "unconfirmed revisions are indexed asynchronously via ChunkIndexWorker and replay enqueues once",
       %{a: a} do
    {id, revision} = register(a)
    assert {^id, ^revision} = register(a)
    assert_enqueued_embedding(revision)

    rev = Repo.get!(FactRevision, revision)
    profile = ChunkIndex.profile()

    expect(AIMock, :embed_documents, fn ["Subject", "A"] -> {:error, {:transport, :timeout}} end)

    job = %Oban.Job{
      args: %{"revision_id" => rev.document_revision_id, "index_profile" => profile}
    }

    assert {:error, _} = ChunkIndexWorker.perform(job)

    expect(AIMock, :embed_documents, fn ["Subject", "A"] -> {:ok, [vector(0), vector(0)]} end)
    assert :ok = ChunkIndexWorker.perform(job)
    assert :ok = ChunkIndexWorker.perform(job)

    assert Repo.get_by!(ChunkIndexState,
             revision_id: rev.document_revision_id,
             index_profile: profile
           ).state == :ready

    assert {:ok, []} = Facts.list()
  end

  test "label filtering happens before recall of 50, then rerank defaults to 10", %{a: audit} do
    {:ok, one} = RintoPMO.PropertyFixture.label("x", "one")
    {:ok, two} = RintoPMO.PropertyFixture.label("x", "two")

    target =
      Enum.map(1..51, fn i ->
        {id, rev} = register(audit, %{request_id: "n-#{i}", statement: "statement #{i}"})
        assert {:ok, _} = confirm(id, rev, nil, audit)
        bind(id, one.id, audit)
        bind(id, two.id, audit)
        seed_vector(rev, vector(i / 100))
        rev
      end)
      |> Enum.at(49)

    {unready, blank} = register(audit, %{request_id: "unready"})
    assert {:ok, _} = confirm(unready, blank, nil, audit)
    bind(unready, one.id, audit)

    {out, out_rev} = register(audit, %{request_id: "out"})
    assert {:ok, _} = confirm(out, out_rev, nil, audit)
    seed_vector(out_rev, vector(0))

    assert {:ok, all} = Facts.list(%{label_ids: [one.id, two.id, one.id]})
    assert {:ok, any} = Facts.list(%{label_ids: [one.id, two.id], label_match: "any"})
    assert length(all) == 51 and length(any) == 52
    assert Enum.any?(any, &(&1.fact_id == unready))
    refute Enum.any?(any, &(&1.fact_id == out))
    assert {:error, :validation_error, _} = Facts.list(%{label_ids: []})
    assert {:error, :validation_error, _} = Facts.list(%{label_match: "all"})
    assert {:error, :fact_index_updating} = Facts.list(%{q: "search", label_ids: [one.id]})
    refute Repo.get!(FactRevision, blank).embedding

    expect(AIMock, :embed_query, fn "search" -> {:ok, vector(0)} end)

    expect(AIMock, :rerank, fn "search", texts ->
      assert texts == Enum.map(1..50, &"statement #{&1}")
      {:ok, Enum.map(0..49, &%{index: &1, score: &1 / 50})}
    end)

    assert {:ok, [%{revision_id: ^target} | _] = ranked} =
             Facts.list(%{q: "search", label_ids: [one.id, two.id]})

    assert length(ranked) == 10
    refute Map.has_key?(hd(ranked), :evidence)
  end

  defp register(audit, overrides \\ %{}) do
    attrs = Map.merge(%{subject: "Subject", statement: "A", request_id: "register"}, overrides)

    assert {:ok, %{"fact_id" => id, "pending_revision_id" => rev}} =
             LegacyKnowledgeFixture.register(Facts, attrs, audit)

    {id, rev}
  end

  defp correction(id, base, request_id, fields, audit) do
    input = Map.merge(fields, %{id: id, base_revision_id: base, request_id: request_id})

    assert {:ok, %{"revision_id" => revision}} =
             LegacyKnowledgeFixture.propose(Facts, input, audit)

    revision
  end

  defp confirm(id, rev, base, audit),
    do: Facts.confirm(%{id: id, revision_id: rev, expected_current_revision_id: base}, audit)

  defp reject(id, rev, audit), do: Facts.reject(%{id: id, revision_id: rev}, audit)
  defp audit, do: %{actor_id: insert(:multica_agent).id, channel: "mcp"}
  defp vector(y), do: [1.0, y * 1.0 | List.duplicate(0.0, 1_022)]

  defp seed_vector(id, vector) do
    rev = Repo.get!(FactRevision, id)
    profile = ChunkIndex.profile()

    Repo.update_all(
      from(s in ChunkIndexState,
        where: s.revision_id == ^rev.document_revision_id and s.index_profile == ^profile
      ),
      set: [state: :ready]
    )

    Repo.update_all(
      from(c in Chunk,
        where: c.revision_id == ^rev.document_revision_id and c.index_profile == ^profile
      ),
      set: [embedding: Pgvector.new(vector)]
    )
  end

  defp bind(id, label_id, audit),
    do: assert({:ok, _} = Labels.bind(:fact, id, {:id, label_id}, audit))

  defp assert_enqueued_embedding(revision),
    do: assert([_job] = Repo.all(embedding_jobs(revision)))

  defp embedding_jobs(revision) do
    phys_id =
      case Repo.get(FactRevision, revision) do
        %FactRevision{document_revision_id: id} -> id
        nil -> "missing"
      end

    from j in Oban.Job,
      where:
        j.worker == "RintoPMO.Documents.ChunkIndexWorker" and
          fragment("?->>'revision_id' = ?", j.args, ^phys_id)
  end

  defp change_payloads(id, change) do
    receipts =
      Repo.all(
        from r in Receipt,
          where:
            fragment("?->>'fact_id' = ? AND ?->>'change' = ?", r.payload, ^id, r.payload, ^change),
          order_by: [r.accepted_at, r.id]
      )

    assert Enum.all?(receipts, &(&1.job_id && Repo.get!(Oban.Job, &1.job_id)))
    assert length(Enum.uniq_by(receipts, & &1.event_id)) == length(receipts)

    if change == "exploration_requested",
      do: assert(Enum.all?(receipts, &(&1.type == "fact.exploration_requested")))

    Enum.map(receipts, & &1.payload)
  end
end
