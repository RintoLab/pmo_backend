defmodule RintoPMO.Documents.D2ContentStorageTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.Documents.{
    Category,
    Chunk,
    ChunkIndex,
    ChunkIndexState,
    ChunkIndexWorker,
    ContentBlocks,
    Document,
    DocumentRevision,
    NativeDocuments,
    NativeSearch,
    RevisionEvent,
    Scope,
    WorkingCopy
  }

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.PublishWebhooks.Delivery

  setup do
    %{owner: insert(:human_profile), agent: insert(:multica_agent)}
  end

  test "first revision and direct title update preserve the source and bind each Creator and event",
       c do
    body = "# 同名\n\n~~~text\n## nested\n~~~\n\n### Next\n甲🙂\n"
    assert {:ok, document} = create(c.owner, "同名", body)
    initial = document.latest_revision
    assert initial.creator_id == c.owner.id
    assert document.status == nil and document.kind == nil and document.locked == false
    assert Scope.ownership(document) == :native

    assert {:ok, %{outcome: :published, revision: revision}} =
             edit(document, c.agent, %{"title" => "new", "creator_id" => c.owner.id})

    assert revision.parent_id == initial.id
    assert revision.creator_id == c.agent.id
    assert Enum.map(initial.blocks, & &1.block_id) == Enum.map(revision.blocks, & &1.block_id)
    assert {"new", ^body} = ContentBlocks.title_and_markdown(revision.blocks)
    refute Repo.get!(DocumentRevision, initial.id).is_latest
    assert Repo.get!(DocumentRevision, revision.id).is_latest
    assert Repo.get!(RevisionEvent, revision.id).creator_id == c.agent.id
    assert Repo.aggregate(RevisionEvent, :count) == 2
    assert published_receipts(document.id) == ["document.created", "document.updated"]
    assert Repo.aggregate(Delivery, :count) == 0
    assert Repo.aggregate(WorkingCopy, :count) == 0

    current = %{document | latest_revision: revision}
    assert {:ok, %{outcome: :unchanged}} = edit(current, c.agent, %{"title" => "new"})
    assert Repo.aggregate(RevisionEvent, :count) == 2

    assert {:error, :stale_document, %{current_revision_id: id}} =
             edit(document, c.owner, %{"title" => "stale"})

    assert id == revision.id
  end

  test "public event admission failure rolls back the head, internal event and index job", c do
    {:ok, document} = create(c.owner, "Original", "Body")
    previous = document.latest_revision
    jobs = Repo.aggregate(Oban.Job, :count)
    chunks = Repo.aggregate(Chunk, :count)

    Repo.query!(
      "ALTER TABLE bus_receipts ADD CONSTRAINT d2_probe CHECK (type <> 'document.updated')"
    )

    assert {:error, :admission_unavailable, %{}} =
             edit(document, c.agent, %{"title" => "Refused"})

    assert Repo.get!(DocumentRevision, previous.id).is_latest
    assert Repo.aggregate(DocumentRevision, :count) == 1
    assert Repo.aggregate(RevisionEvent, :count) == 1
    assert Repo.aggregate(Chunk, :count) == chunks
    assert Repo.aggregate(Oban.Job, :count) == jobs
    assert published_receipts(document.id) == ["document.created"]
  end

  test "manual draft identity is retired on clean, and save/lock never generates an event", c do
    {:ok, document} = create(c.owner, "Original", "Body")
    assert {:error, :forbidden, %{}} = set_lock(document, c.agent, true)
    assert {:ok, locked} = set_lock(document, c.owner, true)
    assert locked.latest_revision.id == document.latest_revision.id

    assert {:ok, %{working_copy: one}} = draft(locked, c.agent, nil, 0, "Draft")
    assert one.version == 1

    {:ok, disabled} =
      c.agent
      |> Ecto.Changeset.change(enabled: false, archived_at: DateTime.utc_now())
      |> Repo.update()

    assert {:error, :unpublished_changes,
            %{blockers: [%{actor_id: actor}], proposal_count: 1, pending_count: 0}} =
             set_lock(locked, c.owner, false)

    assert actor == disabled.id

    {:ok, enabled} =
      disabled |> Ecto.Changeset.change(enabled: true, archived_at: nil) |> Repo.update()

    assert {:ok, %{working_copy: %{id: nil, version: 0, persisted: false}}} =
             draft(locked, enabled, one.id, one.version, "Original")

    assert {:ok, unlocked} = set_lock(locked, c.owner, false)
    assert {:error, :publish_mode_conflict, _} = draft(unlocked, enabled, nil, 0, "Late draft")
    assert {:ok, relocked} = set_lock(unlocked, c.owner, true)

    assert {:error, :working_copy_conflict, _} =
             draft(relocked, enabled, one.id, one.version, "Late draft")

    assert {:ok, %{working_copy: two}} = draft(relocked, enabled, nil, 0, "Draft")
    assert one.id != two.id and one.version == two.version
    assert Repo.aggregate(RevisionEvent, :count) == 1
    assert published_receipts(document.id) == ["document.created"]
  end

  test "wrong binding, legacy command shape and all direct forbidden draft keys refuse without writing",
       c do
    {:ok, document} = create(c.owner, "Original", "Body")
    command = direct(document, %{"title" => "Replayed"})

    assert {:error, :document_scope_conflict, _} =
             NativeDocuments.update_content(document.id, c.agent, %{
               command
               | "scope_binding_id" => UUIDv7.generate()
             })

    assert {:error, :intent_required, %{missing: ["intent"]}} =
             NativeDocuments.update_content(document.id, c.agent, Map.delete(command, "intent"))

    for {key, value} <- [
          {"working_copy_id", nil},
          {"working_copy_version", 0},
          {"resolve_pending_ids", []}
        ] do
      assert {:error, :validation_error, _} =
               NativeDocuments.update_content(document.id, c.agent, Map.put(command, key, value))
    end

    assert Repo.aggregate(RevisionEvent, :count) == 1
    assert Repo.aggregate(WorkingCopy, :count) == 0
  end

  test "empty title stages no chunk; a late real job fills only its previous revision", c do
    {:ok, document} = create(c.owner, "", "# 正文\n\n" <> String.duplicate("甲🙂", 400))
    previous = document.latest_revision

    assert {:ok, %{outcome: :published, revision: next}} =
             edit(document, c.agent, %{"title" => "标题"})

    profile = ChunkIndex.profile()

    [title | body] = previous.blocks
    assert body != []
    refute Repo.exists?(from chunk in Chunk, where: chunk.document_block_id == ^title.id)
    jobs = Repo.all(from j in Oban.Job, where: j.worker == "RintoPMO.Documents.ChunkIndexWorker")
    first_job = Enum.find(jobs, &(&1.args["revision_id"] == previous.id))
    assert first_job

    expect(RintoPMO.AIMock, :embed_documents, fn _ -> {:error, {:transport, :unavailable}} end)
    assert {:error, {:transport, :unavailable}} = ChunkIndexWorker.perform(first_job)

    assert Repo.get_by!(ChunkIndexState, revision_id: previous.id, index_profile: profile).state ==
             :failed

    expect(RintoPMO.AIMock, :embed_documents, fn texts ->
      assert Enum.join(texts) == Enum.map_join(body, & &1.content)
      {:ok, Enum.map(texts, fn _ -> List.duplicate(0.5, 1024) end)}
    end)

    assert :ok = ChunkIndexWorker.perform(first_job)

    assert Repo.get_by!(ChunkIndexState, revision_id: previous.id, index_profile: profile).state ==
             :ready

    assert Repo.get_by!(ChunkIndexState, revision_id: next.id, index_profile: profile).state ==
             :building

    assert Repo.get!(DocumentRevision, next.id).is_latest

    refute Repo.exists?(
             from chunk in Chunk,
               where: chunk.revision_id == ^previous.id and is_nil(chunk.embedding)
           )
  end

  test "batched rebuild isolates profiles, does not reindex dedicated revisions, and keeps all history",
       c do
    {:ok, doc} = create(c.owner, "", "甲🙂 retained")
    first = doc.latest_revision
    assert {:ok, %{revision: latest}} = edit(doc, c.agent, %{"title" => "Current"})
    old = ChunkIndex.profile()
    vector = List.duplicate(0.25, 1024)
    embed = fn texts -> {:ok, Enum.map(texts, fn _ -> vector end)} end
    assert :ok = ChunkIndex.fill(first.id, old, embed)
    assert :ok = ChunkIndex.fill(latest.id, old, embed)

    hidden =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    hidden_rev = Repo.insert!(%DocumentRevision{document_id: hidden.id, creator_id: c.owner.id})
    config = Application.fetch_env!(:rinto_pmo, :ai)
    on_exit(fn -> Application.put_env(:rinto_pmo, :ai, config) end)

    Application.put_env(
      :rinto_pmo,
      :ai,
      Keyword.put(config, :embedding_model, "synthetic-next-model")
    )

    new = ChunkIndex.profile()
    refute new == old

    assert {:ok, %{data: [], index_status: :building}} =
             NativeSearch.search("retained", type: "block")

    assert {:ok, %{count: 1, next: cursor}} = ChunkIndex.rebuild_batch(1)
    assert cursor == first.id
    assert {:ok, %{count: 1, next: next_cursor}} = ChunkIndex.rebuild_batch(1, cursor)
    assert next_cursor == latest.id
    assert {:ok, %{count: 0, next: nil}} = ChunkIndex.rebuild_batch(1, next_cursor)
    assert Repo.get_by(ChunkIndexState, revision_id: hidden_rev.id, index_profile: new) == nil
    assert :ok = ChunkIndex.fill(first.id, new, embed)

    assert {:ok, %{data: [], index_status: :building}} =
             NativeSearch.search("retained", type: "block")

    assert :ok = ChunkIndex.fill(latest.id, new, embed)
    before = Repo.aggregate(Chunk, :count)
    assert {:ok, %{count: 2, next: nil}} = ChunkIndex.rebuild_batch()
    assert Repo.aggregate(Chunk, :count) == before

    expect(RintoPMO.AIMock, :embed_query, fn "retained" -> {:ok, vector} end)

    expect(RintoPMO.AIMock, :rerank, fn "retained", ["Current", "甲🙂 retained"] ->
      {:ok, [%{index: 1, score: 0.9}]}
    end)

    assert {:ok, %{data: [hit], index_status: :ready}} =
             NativeSearch.search("retained", type: "block")

    assert hit.revision_id == latest.id and hit.block_id == List.last(first.blocks).block_id
    assert Repo.get!(DocumentRevision, latest.id).is_latest
    assert Repo.get!(DocumentRevision, first.id).parent_id == nil

    assert Repo.get_by!(ChunkIndexState, revision_id: latest.id, index_profile: old).state ==
             :ready

    assert Repo.aggregate(RevisionEvent, :count) == 2
  end

  test "scope and category constraints enforce blocks_v2 and reject invalid D2 structure", c do
    doc = insert(:document)
    assert Repo.get!(Document, doc.id).content_format == :blocks_v2
    refute Repo.get!(Document, doc.id).locked
    requirement = %{doc | requirement_id: UUIDv7.generate(), scope_binding_id: nil}

    attrs = %{
      "scope" => "requirement",
      "scope_binding_id" => nil,
      "expected_requirement_id" => requirement.requirement_id
    }

    assert :ok = Scope.verify_binding(requirement, attrs)

    assert {:error, {:intent_required, %{missing: ["scope_binding_id"]}}} =
             Scope.verify_binding(requirement, Map.delete(attrs, "scope_binding_id"))

    assert {:error, {:document_scope_conflict, _}} =
             Scope.verify_binding(requirement, %{attrs | "scope_binding_id" => UUIDv7.generate()})

    category = Repo.insert!(Category.changeset(%Category{}, %{name: "  Task  "}))
    assert category.name == "Task"

    assert {:error, changeset} =
             Repo.insert(Category.changeset(%Category{}, %{name: "task"}), mode: :savepoint)

    assert errors_on(changeset).name == ["has already been taken"]

    {:ok, document} =
      NativeDocuments.create(c.owner, %{
        "scope" => "native",
        "title" => "Scoped",
        "markdown" => "",
        "category_id" => category.id
      })

    assert document.category_id == category.id
    id = Ecto.UUID.dump!(document.id)

    assert {:error, %Postgrex.Error{postgres: %{constraint: "documents_is_native_immutable"}}} =
             Repo.query("UPDATE documents SET is_native=false WHERE id=$1", [id],
               mode: :savepoint
             )

    assert {:error, %Postgrex.Error{postgres: %{constraint: "documents_content_scope_check"}}} =
             Repo.query("UPDATE documents SET locked=NULL WHERE id=$1", [id], mode: :savepoint)
  end

  defp create(actor, title, markdown),
    do:
      NativeDocuments.create(actor, %{
        "scope" => "native",
        "title" => title,
        "markdown" => markdown
      })

  defp edit(document, actor, attrs),
    do: NativeDocuments.update_content(document.id, actor, direct(document, attrs))

  defp direct(document, attrs),
    do:
      Map.merge(
        scope(document),
        Map.merge(%{"intent" => "publish_now", "expected_mode" => "direct"}, attrs)
      )

  defp set_lock(document, actor, locked),
    do:
      NativeDocuments.update_lock(
        document.id,
        actor,
        Map.merge(scope(document), %{"expected_locked" => document.locked, "locked" => locked})
      )

  defp draft(document, actor, id, version, title),
    do:
      NativeDocuments.update_content(
        document.id,
        actor,
        Map.merge(scope(document), %{
          "intent" => "proposal_only",
          "expected_mode" => "manual",
          "working_copy_id" => id,
          "working_copy_version" => version,
          "title" => title
        })
      )

  defp scope(document),
    do: %{
      "scope" => "native",
      "scope_binding_id" => document.scope_binding_id,
      "base_revision_id" => document.latest_revision.id
    }

  defp published_receipts(document_id),
    do:
      Repo.all(
        from r in Receipt,
          where: fragment("?->>'document_id'", r.payload) == ^document_id,
          order_by: r.type,
          select: r.type
      )
end
