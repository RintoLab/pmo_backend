defmodule RintoPMO.Documents.D2ContentConcurrencyTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox

  alias RintoPMO.{Documents, MCPCredentials, PendingResolutionFixture, Repo, Tasks}

  alias RintoPMO.Documents.{
    ChangeSnapshot,
    ContentBlocks,
    Document,
    DocumentBlock,
    DocumentRevision,
    NativeDocuments,
    PendingResolution,
    PendingResolutions,
    RevisionEvent,
    WorkingCopies,
    WorkingCopy
  }

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.References.Proposals
  alias RintoPMO.Tasks.{DocumentEntry, DocumentSync}
  alias RintoPMO.Tasks.Task, as: PMOTask

  test "independent transactions on the same head commit one Creator and one event" do
    supervisor = start_supervised!(Task.Supervisor)
    {first, second, document, head} = Sandbox.unboxed_run(Repo, &seed/0)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> clean(document, [first, second]) end) end)

    args = %{
      "scope" => "native",
      "scope_binding_id" => document.scope_binding_id,
      "base_revision_id" => head.id,
      "intent" => "publish_now",
      "expected_mode" => "direct"
    }

    assert {:ok, {winner, contender}} =
             Sandbox.unboxed_run(Repo, fn ->
               Repo.transact(fn ->
                 Repo.one!(from d in Document, where: d.id == ^document.id, lock: "FOR UPDATE")
                 caller = self()
                 holder = pg_pid()

                 contender =
                   Task.Supervisor.async_nolink(supervisor, fn ->
                     Sandbox.unboxed_run(Repo, fn ->
                       send(caller, {:started, pg_pid()})

                       edit = %{
                         "block_ops" => [
                           %{
                             "op" => "update",
                             "block_id" => List.last(head.blocks).block_id,
                             "content" => "Second actor"
                           }
                         ]
                       }

                       NativeDocuments.update_content(document.id, second, Map.merge(args, edit))
                     end)
                   end)

                 assert_receive {:started, backend}, 3_000
                 await_lock(backend, holder, System.monotonic_time(:millisecond) + 3_000)

                 assert {:ok, %{outcome: :published, revision: winner}} =
                          NativeDocuments.update_content(
                            document.id,
                            first,
                            Map.put(args, "title", "First actor")
                          )

                 {:ok, {winner, contender}}
               end)
             end)

    assert {:error, :stale_document, %{current_revision_id: id}} = Task.await(contender, 5_000)
    assert id == winner.id

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.aggregate(
               from(r in DocumentRevision, where: r.document_id == ^document.id),
               :count
             ) == 2

      assert [recorded] = Repo.all(from e in RevisionEvent, where: e.document_id == ^document.id)
      assert recorded.creator_id == first.id and recorded.revision_id == winner.id
      assert Enum.map(winner.blocks, & &1.block_id) == Enum.map(head.blocks, & &1.block_id)
      assert {"First actor", "Original body"} = ContentBlocks.title_and_markdown(winner.blocks)
    end)
  end

  test "file_breakdown and task sync both refuse the old head after waiting on the writing connection" do
    Mox.stub_with(RintoPMO.DocumentsMock, Documents)
    supervisor = start_supervised!(Task.Supervisor)
    {requirement, agent, d, head} = Sandbox.unboxed_run(Repo, &seed_legacy/0)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> clean_legacy(requirement, agent, d) end) end)

    {:ok, {new_head, filing, syncing}} =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.transact(fn ->
          lock(d)
          filing = on_connection(supervisor, fn -> Tasks.file_breakdown(d) end)
          await_started(filing)

          syncing =
            on_connection(supervisor, fn ->
              DocumentSync.sync(d, %{
                "base_revision_id" => head.id,
                "tasks" => [%{"key" => "T001", "title" => "Old material", "description" => nil}]
              })
            end)

          await_started(syncing)
          new_head = insert_revision_after(head, document: d, title: "Superseding head")
          {:ok, {new_head, filing, syncing}}
        end)
      end)

    assert {:error, :stale_document, %{current_revision_id: id}} = Task.await(filing, 5_000)
    assert id == new_head.id

    assert {:error, :stale_document, %{base_revision_id: old_id, latest_revision_id: ^id}} =
             Task.await(syncing, 5_000)

    assert old_id == head.id

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.get!(Document, d.id).status == :formal
      refute Repo.exists?(from task in PMOTask, where: task.requirement_id == ^requirement.id)
      refute Repo.exists?(from e in DocumentEntry, where: e.document_id == ^d.id)
    end)
  end

  test "a cited proposal with a parent locked by another connection cannot be frozen in flight" do
    supervisor = start_supervised!(Task.Supervisor)
    {requirement, agent, d, head} = Sandbox.unboxed_run(Repo, &seed_legacy/0)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> clean_legacy(requirement, agent, d) end) end)

    id =
      Sandbox.unboxed_run(Repo, fn ->
        assert {:ok, %{outcome: :working_copy_saved}} =
                 Documents.update_scoped_content(d, agent, %{
                   "scope" => "requirement",
                   "scope_binding_id" => d.scope_binding_id,
                   "expected_requirement_id" => requirement.id,
                   "base_revision_id" => head.id,
                   "expected_mode" => "manual",
                   "intent" => "proposal_only",
                   "working_copy_id" => nil,
                   "working_copy_version" => 0,
                   "title" => "Draft only"
                 })

        assert {:ok, %{proposals: [%{"id" => proposal_id}]}} = WorkingCopies.review(d)
        proposal_id
      end)

    text = "Cite [this change](rinto://proposal/#{id})."

    assert {:ok, :checked} =
             Sandbox.unboxed_run(Repo, fn ->
               Repo.transact(fn ->
                 lock(d)

                 caller =
                   on_connection(supervisor, fn ->
                     Repo.transact(fn repo ->
                       with :ok <- Proposals.bind(repo, [text]), do: {:ok, :bound}
                     end)
                   end)

                 assert_receive {:attempt, ref, _}, 3_000
                 assert ref == caller.ref

                 assert {:error, {:proposal_expired, %{proposal_id: ^id}}} =
                          Task.await(caller, 3_000)

                 refute Repo.get(ChangeSnapshot, id)
                 {:ok, :checked}
               end)
             end)
  end

  for winner <- [:save, :unlock] do
    @winner winner
    test "same-head save versus unlock with #{@winner} admitted first" do
      supervisor = start_supervised!(Task.Supervisor)
      {owner, author, doc} = Sandbox.unboxed_run(Repo, &seed_locked/0)
      on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> clean(doc, [owner, author]) end) end)

      input = lock_packet(doc)

      unlock = fn ->
        NativeDocuments.update_lock(
          doc.id,
          owner,
          Map.merge(input, %{"expected_locked" => true, "locked" => false})
        )
      end

      save = fn ->
        NativeDocuments.update_content(
          doc.id,
          author,
          Map.merge(input, %{
            "intent" => "proposal_only",
            "expected_mode" => "manual",
            "working_copy_id" => nil,
            "working_copy_version" => 0,
            "title" => "Only a draft"
          })
        )
      end

      {first, second} = if @winner == :save, do: {save, unlock}, else: {unlock, save}

      assert {:ok, waiter} =
               Sandbox.unboxed_run(Repo, fn ->
                 Repo.transact(fn ->
                   lock(doc)
                   passer = on_connection(supervisor, second)
                   await_started(passer)
                   assert {:ok, _} = first.()
                   {:ok, passer}
                 end)
               end)

      case @winner do
        :save ->
          assert {:error, :unpublished_changes, %{proposal_count: 1, pending_count: 0}} =
                   Task.await(waiter, 5_000)

        :unlock ->
          assert {:error, :publish_mode_conflict, %{publish_mode: "direct"}} =
                   Task.await(waiter, 5_000)
      end

      Sandbox.unboxed_run(Repo, fn ->
        assert Repo.get!(Document, doc.id).locked == (@winner == :save)
        assert Repo.get!(DocumentRevision, doc.latest_revision.id).is_latest

        assert Repo.aggregate(from(w in WorkingCopy, where: w.document_id == ^doc.id), :count) ==
                 if(@winner == :save, do: 1, else: 0)

        assert Repo.aggregate(from(e in RevisionEvent, where: e.document_id == ^doc.id), :count) ==
                 1
      end)
    end
  end

  for change <- [:revoke, :disable, :remove_grant] do
    @change change
    test "#{change} admitted while a protected save is waiting on the parent lock" do
      supervisor = start_supervised!(Task.Supervisor)

      {fixture, credential} =
        Sandbox.unboxed_run(Repo, fn ->
          owner = insert(:human_profile)
          author = insert(:multica_agent)
          fixture = PendingResolutionFixture.seed(owner, author)

          credential =
            Repo.insert!(%MCPCredentials.Credential{
              actor_id: author.id,
              issued_by_id: owner.id,
              capability_keys: ["tool:document-update_content"],
              digest: :crypto.strong_rand_bytes(32)
            })

          {fixture, credential}
        end)

      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.delete!(credential)
          Repo.delete_all(from s in ChangeSnapshot, where: s.document_id == ^fixture.doc.id)
          clean(fixture.doc, [fixture.owner, fixture.author])
        end)
      end)

      attrs =
        Map.merge(PendingResolutionFixture.scope(fixture.doc), %{
          "intent" => "proposal_only",
          "expected_mode" => "manual",
          "working_copy_id" => fixture.blocker.working_copy_id,
          "working_copy_version" => fixture.blocker.working_copy_version,
          "resolve_pending_ids" => [fixture.p],
          "title" => "Must not be saved"
        })

      assert {:ok, waiter} =
               Sandbox.unboxed_run(Repo, fn ->
                 Repo.transact(fn ->
                   lock(fixture.doc)

                   waiter =
                     on_connection(supervisor, fn ->
                       Documents.update_scoped_content(
                         fixture.doc,
                         fixture.author,
                         attrs,
                         {:mcp, credential.id}
                       )
                     end)

                   await_started(waiter)

                   case @change do
                     :revoke ->
                       :ok = MCPCredentials.revoke(fixture.owner, credential.id)

                     :disable ->
                       fixture.author
                       |> Ecto.Changeset.change(enabled: false, archived_at: DateTime.utc_now())
                       |> Repo.update!()

                     :remove_grant ->
                       credential |> Ecto.Changeset.change(capability_keys: []) |> Repo.update!()
                   end

                   {:ok, waiter}
                 end)
               end)

      assert {:error, :forbidden, %{}} = Task.await(waiter, 5_000)

      Sandbox.unboxed_run(Repo, fn ->
        assert Repo.get!(WorkingCopy, fixture.blocker.working_copy_id).pending == [fixture.item]
        refute Repo.exists?(from r in PendingResolution, where: r.document_id == ^fixture.doc.id)
        assert Repo.get!(DocumentRevision, fixture.doc.latest_revision.id).is_latest
      end)
    end
  end

  test "a history read waiting on the parent cannot outlive an earlier actor disable" do
    supervisor = start_supervised!(Task.Supervisor)

    fixture =
      Sandbox.unboxed_run(Repo, fn ->
        PendingResolutionFixture.seed(insert(:human_profile), insert(:multica_agent))
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from s in ChangeSnapshot, where: s.document_id == ^fixture.doc.id)
        clean(fixture.doc, [fixture.owner, fixture.author])
      end)
    end)

    assert {:ok, waiter} =
             Sandbox.unboxed_run(Repo, fn ->
               Repo.transact(fn ->
                 lock(fixture.doc)

                 waiter =
                   on_connection(supervisor, fn ->
                     PendingResolutions.list(fixture.author, fixture.doc.id, %{})
                   end)

                 await_started(waiter)

                 fixture.author
                 |> Ecto.Changeset.change(enabled: false, archived_at: DateTime.utc_now())
                 |> Repo.update!()

                 {:ok, waiter}
               end)
             end)

    assert {:error, :forbidden, %{}} = Task.await(waiter, 5_000)
  end

  defp seed_locked do
    owner = insert(:human_profile)
    author = insert(:multica_agent)

    {:ok, doc} =
      NativeDocuments.create(owner, %{
        "scope" => "native",
        "title" => "Original",
        "markdown" => "Current"
      })

    {:ok, locked} =
      NativeDocuments.update_lock(
        doc.id,
        owner,
        Map.merge(lock_packet(doc), %{"expected_locked" => false, "locked" => true})
      )

    {owner, author, locked}
  end

  defp lock_packet(doc) do
    %{
      "scope" => "native",
      "scope_binding_id" => doc.scope_binding_id,
      "base_revision_id" => doc.latest_revision.id
    }
  end

  defp lock(d), do: Repo.one!(from row in Document, where: row.id == ^d.id, lock: "FOR UPDATE")

  defp on_connection(supervisor, fun) do
    parent = self()

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Sandbox.unboxed_run(Repo, fn ->
          receive do
            {:go, ref} -> send(parent, {:attempt, ref, pg_pid()})
          end

          fun.()
        end)
      end)

    send(task.pid, {:go, task.ref})
    task
  end

  defp await_started(task) do
    assert_receive {:attempt, ref, backend}, 3_000
    assert ref == task.ref
    await_lock(backend, pg_pid(), System.monotonic_time(:millisecond) + 3_000)
  end

  defp seed_legacy do
    agent = insert(:multica_agent)
    requirement = insert(:requirement)

    {:ok, draft} =
      Documents.create_document(%{
        title: "Task document",
        actor_id: agent.id,
        kind: :task,
        requirement_id: requirement.id,
        markdown: "## Work package\n\n### Start work"
      })

    {:ok, d} = Documents.formalize_document(draft)
    {requirement, agent, d, draft.latest_revision}
  end

  defp clean_legacy(requirement, agent, doc) do
    Repo.delete_all(from t in PMOTask, where: t.requirement_id == ^requirement.id)
    Repo.delete_all(from s in ChangeSnapshot, where: s.document_id == ^doc.id)
    clean(doc, [])
    req_doc_id = requirement.document_id
    Repo.delete!(requirement)

    if req_doc_id do
      case Repo.get(Document, req_doc_id) do
        %Document{} = req_doc -> clean(req_doc, [])
        nil -> :ok
      end
    end

    Repo.delete!(agent)
  end

  defp seed do
    first = insert(:multica_agent)
    second = insert(:multica_agent)

    doc =
      Repo.insert!(%Document{
        content_format: :blocks_v2,
        locked: false,
        status: nil,
        kind: nil,
        scope_binding_id: UUIDv7.generate()
      })

    rev = Repo.insert!(%DocumentRevision{document_id: doc.id, creator_id: first.id})
    bodies = ContentBlocks.initialize(%{title: "Original", body: ["Original body"]}, first.id)

    blocks =
      for {body, position} <- Enum.with_index(bodies),
          do:
            Repo.insert!(
              struct(DocumentBlock, Map.merge(body, %{revision_id: rev.id, position: position}))
            )

    {first, second, doc, %{rev | blocks: blocks}}
  end

  defp clean(document, actors) do
    revision_ids =
      Repo.all(from r in DocumentRevision, where: r.document_id == ^document.id, select: r.id)

    receipts =
      Repo.all(from r in Receipt, where: fragment("?->>'document_id'", r.payload) == ^document.id)

    job_ids = Enum.map(receipts, & &1.job_id)
    receipt_ids = Enum.map(receipts, & &1.id)

    Repo.delete_all(
      from j in Oban.Job,
        where: j.id in ^job_ids or fragment("?->>'revision_id'", j.args) in ^revision_ids
    )

    Repo.delete_all(from r in Receipt, where: r.id in ^receipt_ids)
    Repo.delete_all(from e in RevisionEvent, where: e.document_id == ^document.id)
    Repo.delete!(document)
    Enum.each(actors, &Repo.delete!/1)
  end

  defp pg_pid do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp await_lock(backend, holder, deadline) do
    query = """
    WITH RECURSIVE blockers(pid) AS (
      SELECT unnest(pg_blocking_pids($2::integer))
      UNION
      SELECT unnest(pg_blocking_pids(pid)) FROM blockers
    ) SELECT EXISTS (SELECT 1 FROM blockers WHERE pid = $1::integer)
    """

    case Repo.query!(query, [holder, backend]).rows do
      [[true]] ->
        :ok

      [[false]] ->
        assert System.monotonic_time(:millisecond) < deadline,
               "the second database connection did not wait for the head lock"

        await_lock(backend, holder, deadline)
    end
  end
end
