defmodule RintoPMO.Knowledge.SkillRevisionConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.EventBus.Receipt

  alias RintoPMO.Knowledge.{
    Change,
    Fact,
    FactRevision,
    Skill,
    SkillRevision,
    SkillRevisionFile,
    SkillRevisions,
    SkillRevisionSource
  }

  alias RintoPMO.Repo

  test "only one writer on separate database connections can append from the same base" do
    attrs = %{
      name: "Skill",
      summary: "Same base",
      body: "Base body",
      files: [%{path: "original", content: "base"}]
    }

    assert {:ok, {audits, %{id: id, revision_id: base}}} = seed(attrs)

    cleanup(id, audits)
    replacement = [%{path: "new", content: "replacement"}]
    parent = self()

    tasks =
      for {audit, number} <- Enum.with_index(audits, 1) do
        Task.async(fn ->
          db(fn ->
            send(parent, {:ready, self()})

            receive do
              :append ->
                input =
                  Map.merge(attrs, %{
                    skill_id: id,
                    base_revision_id: base,
                    body: "Writer #{number}"
                  })

                input =
                  if number == 1,
                    do: Map.delete(input, :files),
                    else: Map.put(input, :files, replacement)

                SkillRevisions.create(input, audit)
            end
          end)
        end)
      end

    for %Task{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    Enum.each(tasks, &send(&1.pid, :append))

    outcomes = Enum.zip(["Writer 1", "Writer 2"], Task.await_many(tasks))

    assert [{body, {:ok, %{id: ^id, content_seq: 2, revision_id: next}}}] =
             Enum.filter(outcomes, &match?({_, {:ok, _}}, &1))

    assert [{_, {:error, :skill_revision_conflict, %{current_revision_id: ^next}}}] =
             Enum.filter(outcomes, &match?({_, {:error, _, _}}, &1))

    expected = if body == "Writer 1", do: attrs.files, else: replacement
    original = attrs.files

    assert {:ok,
            %{
              revision_id: ^next,
              files: ^expected,
              body: ^body,
              revisions: [
                %{revision_id: ^next, files: ^expected},
                %{revision_id: ^base, files: ^original}
              ]
            }} =
             db(fn -> SkillRevisions.show(%{id: id, include_revisions: true}) end)

    assert db(fn ->
             Repo.aggregate(from(r in SkillRevision, where: r.skill_id == ^id), :count)
           end) == 2
  end

  test "history and files stay anchored to the current revision read before an append" do
    initial = %{
      name: "Skill",
      summary: "Reader",
      body: "first",
      files: [%{path: "A", content: "1"}]
    }

    assert {:ok, {[audit | _] = audits, %{id: id, revision_id: base}}} = seed(initial)
    cleanup(id, audits)
    parent = self()

    reader =
      Task.async(fn ->
        handler = make_ref()
        event = Repo.config()[:telemetry_prefix] ++ [:query]

        :ok =
          :telemetry.attach(handler, event, &__MODULE__.pause_reader/4, {self(), parent, handler})

        try do
          db(fn -> SkillRevisions.show(%{id: id, include_revisions: true}) end)
        after
          :telemetry.detach(handler)
        end
      end)

    assert_receive :read_current, 5_000

    append =
      Map.merge(initial, %{skill_id: id, base_revision_id: base, body: "second", files: []})

    assert {:ok, %{content_seq: 2}} = db(fn -> SkillRevisions.create(append, audit) end)
    send(reader.pid, :continue)
    original = initial.files

    assert {:ok,
            %{
              revision_id: ^base,
              files: ^original,
              revisions: [%{revision_id: ^base, files: ^original}]
            }} =
             Task.await(reader)
  end

  def pause_reader(
        _,
        _,
        %{source: "skill_records", query: "SELECT " <> _},
        {reader, parent, handler}
      )
      when reader == self() do
    :telemetry.detach(handler)
    send(parent, :read_current)

    receive do
      :continue -> :ok
    after
      5_000 -> :timeout
    end
  end

  def pause_reader(_, _, _, _), do: :ok

  test "a database error in the second batch rolls back the entire append" do
    attrs = %{
      name: "Skill",
      summary: "Batches",
      body: "Base",
      files: [%{path: "base", content: "old"}]
    }

    assert {:ok, {[audit | _] = audits, %{id: id, revision_id: base}}} = seed(attrs)
    cleanup(id, audits)

    files = for i <- 1..1001, do: %{path: String.pad_leading(to_string(i), 4, "0"), content: "x"}
    source = db(fn -> source_fixture(audit) end)

    append =
      Map.merge(attrs, %{
        skill_id: id,
        base_revision_id: base,
        files: files,
        sources: [source],
        body: "next"
      })

    before = snapshot(id)

    fail_second_batch(append, audit)
    assert snapshot(id) == before

    assert {:ok, %{content_seq: 2, revision_id: next}} =
             db(fn -> SkillRevisions.create(append, audit) end)

    assert {:ok, %{revision_id: ^next, files: ^files}} =
             db(fn -> SkillRevisions.show(%{id: id}) end)
  end

  defp source_fixture(audit) do
    {:ok, %{"fact_id" => fact_id, "pending_revision_id" => rev_id}} =
      RintoPMO.LegacyKnowledgeFixture.register(
        RintoPMO.Knowledge.Facts,
        %{
          subject: "source",
          statement: "text",
          request_id: "skill-source-#{System.unique_integer([:positive])}"
        },
        audit
      )

    %{source_id: fact_id, source_revision_id: rev_id}
  end

  defp snapshot(id) do
    db(fn ->
      tables = [Skill, SkillRevision, SkillRevisionSource, SkillRevisionFile, Receipt, Oban.Job]
      {Enum.map(tables, &MapSet.new(Repo.all(&1))), Change.list(:skill, id)}
    end)
  end

  # Real transactions: a caller's sandbox rollback must not mask a partial commit.
  defp fail_second_batch(append, audit) do
    handler = make_ref()
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(handler, event, &__MODULE__.record_insert/4, self())

    try do
      db(fn ->
        Repo.query!(
          "ALTER TABLE skill_revision_files ADD CONSTRAINT test_fail_batch CHECK (path <> '1001') NOT VALID"
        )

        assert_raise Postgrex.Error, ~r/test_fail_batch/, fn ->
          SkillRevisions.create(append, audit)
        end
      end)

      assert_received {:file_insert, {:ok, %{num_rows: 1000}}}
      assert_received {:file_insert, {:error, _}}
    after
      :telemetry.detach(handler)

      db(fn ->
        Repo.query!("ALTER TABLE skill_revision_files DROP CONSTRAINT IF EXISTS test_fail_batch")
      end)
    end
  end

  def record_insert(
        _,
        _,
        %{query: ~s(INSERT INTO "skill_revision_files") <> _, result: result},
        pid
      )
      when pid == self(), do: send(pid, {:file_insert, result})

  def record_insert(_, _, _, _), do: :ok

  defp cleanup(id, audits) do
    on_exit(fn ->
      db(fn ->
        Repo.update_all(from(s in Skill, where: s.id == ^id), set: [current_revision_id: nil])
        ids = from r in SkillRevision, where: r.skill_id == ^id, select: r.id
        Repo.delete_all(from f in SkillRevisionFile, where: f.skill_revision_id in subquery(ids))

        Repo.delete_all(
          from s in SkillRevisionSource, where: s.skill_revision_id in subquery(ids)
        )

        Repo.delete_all(from r in SkillRevision, where: r.skill_id == ^id)
        Repo.delete_all(from s in Skill, where: s.id == ^id)

        receipts = from r in Receipt, where: fragment("?->>'resource_id' = ?", r.payload, ^id)
        jobs = Repo.all(from r in receipts, select: r.job_id)
        Repo.delete_all(receipts)
        Repo.delete_all(from j in Oban.Job, where: j.id in ^jobs)

        wire = Ecto.UUID.dump!(id)
        Repo.delete_all(from c in "knowledge_changes", where: c.resource_id == ^wire)
        actors = Enum.map(audits, & &1.actor_id)
        fact_rows = Repo.all(from f in Fact, where: f.actor_id in ^actors)
        fact_ids = Enum.map(fact_rows, & &1.id)
        doc_ids = fact_rows |> Enum.map(& &1.document_id) |> Enum.reject(&is_nil/1)
        fact_wires = Enum.map(fact_ids, &Ecto.UUID.dump!/1)

        Repo.delete_all(from c in "knowledge_changes", where: c.resource_id in ^fact_wires)

        Repo.delete_all(
          from r in "knowledge_requests", where: like(r.request_id, "skill-source-%")
        )

        Repo.delete_all(
          from j in Oban.Job, where: j.worker == "RintoPMO.Documents.ChunkIndexWorker"
        )

        {_, fact_jobs} =
          Repo.delete_all(
            from r in Receipt,
              where:
                fragment(
                  "?->>'fact_id' = ANY(?) OR ?->>'habit_id' = ANY(?) OR ?->>'resource_id' = ANY(?)",
                  r.payload,
                  ^fact_ids,
                  r.payload,
                  ^fact_ids,
                  r.payload,
                  ^fact_ids
                ),
              select: r.job_id
          )

        Repo.delete_all(from j in Oban.Job, where: j.id in ^Enum.reject(fact_jobs, &is_nil/1))

        Repo.update_all(from(f in Fact, where: f.id in ^fact_ids),
          set: [current_revision_id: nil, pending_revision_id: nil]
        )

        Repo.delete_all(from r in FactRevision, where: r.fact_id in ^fact_ids)
        Repo.delete_all(from f in Fact, where: f.id in ^fact_ids)
        delete_docs(doc_ids)
        Repo.delete_all(from a in RintoPMO.Actors.Actor, where: a.id in ^actors)
      end)
    end)
  end

  defp delete_docs([]), do: :ok

  defp delete_docs(doc_ids) do
    Repo.delete_all(from d in RintoPMO.Documents.Document, where: d.id in ^doc_ids)
  end

  defp seed(attrs), do: db(fn -> Repo.transact(fn -> seed_in_transaction(attrs) end) end)

  defp seed_in_transaction(attrs) do
    audits = Enum.map(1..2, fn _ -> %{actor_id: insert(:multica_agent).id, channel: "mcp"} end)
    with {:ok, skill} <- SkillRevisions.create(attrs, hd(audits)), do: {:ok, {audits, skill}}
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
end
