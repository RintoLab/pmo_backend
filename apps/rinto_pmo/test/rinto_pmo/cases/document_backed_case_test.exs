defmodule RintoPMO.Cases.DocumentBackedCaseTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.Cases.{Access, Case, Content, Deletion, Reads, Writes}
  alias RintoPMO.Documents.{Document, DocumentRevision, RevisionEvent}
  alias RintoPMO.Knowledge.{Fact, FactRevision}

  setup do
    actor = insert(:human_profile)
    %{access: Access.web(actor), actor: actor}
  end

  defp attrs(markdown \\ "## Same\nText🙂\n## Same\nText🙂\n") do
    %{"request_id" => UUIDv7.generate(), "title" => "Decision", "markdown" => markdown}
  end

  test "creates dedicated content once, preserves blocks, and appends without indexing", %{
    access: access
  } do
    payload = attrs()

    assert {:ok, %{"id" => id, "revision_id" => first, "replayed" => false}} =
             Content.register(access, payload)

    assert {:ok, %{"id" => ^id, "replayed" => true}} = Content.register(access, payload)

    assert {:error, :request_id_conflict} =
             Content.register(access, %{payload | "title" => "Different"})

    document = Repo.get!(Case, id).document_id
    assert %Document{is_native: false, content_format: :blocks_v2} = Repo.get!(Document, document)

    assert {:ok, %{revision_id: ^first, blocks: [one, two]}} = Reads.show(access, id, "content")
    assert one.content == two.content

    change = %{
      "base_revision_id" => first,
      "block_ops" => [
        %{"op" => "update", "block_id" => two.block_id, "content" => "Corrected🙂\n"}
      ]
    }

    assert {:ok, %{revision_id: second, changed: true}} = Content.update(access, id, change)

    assert {:ok, %{blocks: [^one, %{block_id: two_id, content: "Corrected🙂\n"}]}} =
             Reads.show(access, id, "content")

    assert two_id == two.block_id
    assert {:error, :case_revision_conflict} = Content.update(access, id, change)

    assert {:ok, %{changed: false, revision_id: ^second}} =
             Content.update(access, id, %{change | "base_revision_id" => second})

    assert {:ok, %{blocks: [^one, ^two]}} = Reads.revision(id, first)

    assert Repo.aggregate(from(e in RevisionEvent, where: e.document_id == ^document), :count) ==
             2

    refute Repo.exists?(
             from i in "document_chunk_indexes",
               where: i.revision_id in ^[Ecto.UUID.dump!(first), Ecto.UUID.dump!(second)]
           )

    refute Repo.exists?(
             from j in Oban.Job, where: j.worker == "RintoPMO.Documents.ChunkIndexWorker"
           )

    assert {:error, :not_found} = Reads.revision(id, UUIDv7.generate())
  end

  test "validates each field and leaves no partial edit", %{access: access} do
    assert {:error, :validation_error, %{title: _}} =
             Content.register(access, %{attrs() | "title" => " "})

    assert {:error, :validation_error, %{markdown: _}} = Content.register(access, attrs("\n"))

    assert {:ok, %{"id" => id, "revision_id" => first}} =
             Content.register(access, attrs("One block"))

    assert {:ok, %{blocks: [block]}} = Reads.show(access, id, "content")

    assert {:error, :validation_error, _} =
             Content.update(access, id, %{"base_revision_id" => first, "block_ops" => []})

    assert {:error, :validation_error, _} =
             Content.update(access, id, %{
               "base_revision_id" => first,
               "block_ops" => [%{"op" => "delete", "block_id" => block.block_id}]
             })

    assert {:ok, %{revision_id: ^first}} = Reads.show(access, id)
  end

  test "deletes only the owned three-version closure and rejects stale impact", %{access: access} do
    assert {:ok, %{"id" => id, "revision_id" => first}} = Content.register(access, attrs())

    assert {:ok, %{revision_id: second}} =
             Content.update(access, id, %{"base_revision_id" => first, "title" => "Updated"})

    assert {:ok, %{revision_id: third}} =
             Content.update(access, id, %{"base_revision_id" => second, "title" => "Final"})

    did = Repo.get!(Case, id).document_id

    assert {:ok, %{revision_count: 3, revision_id: ^third, impact_version: stale}} =
             Deletion.impact(access, id, %{})

    request = UUIDv7.generate()
    assert {:ok, %{"changed" => true}} = Writes.mark(access, id, true, request)
    assert {:ok, %{"changed" => true}} = Writes.mark(access, id, false, UUIDv7.generate())
    assert {:ok, %{"replayed" => true}} = Writes.mark(access, id, true, request)
    assert {:error, :case_impact_changed} = Deletion.delete(access, id, stale)

    assert {:ok, %{impact_version: fresh, pending_delete: false}} =
             Deletion.impact(access, id, %{})

    Repo.query!("""
    CREATE FUNCTION pg_temp.fail_case_document_delete() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'case rollback fixture';
    END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER fail_case_document_delete BEFORE DELETE ON documents
    FOR EACH ROW EXECUTE FUNCTION pg_temp.fail_case_document_delete()
    """)

    assert_raise Postgrex.Error, ~r/case rollback fixture/, fn ->
      Deletion.delete(access, id, fresh)
    end

    assert Repo.aggregate(from(e in RevisionEvent, where: e.document_id == ^did), :count) == 3
    assert {:ok, %{impact_version: ^fresh, revision_count: 3}} = Deletion.impact(access, id, %{})
    Repo.query!("DROP TRIGGER fail_case_document_delete ON documents")
    assert {:ok, :deleted} = Deletion.delete(access, id, fresh)
    refute Repo.get(Document, did)
    refute Repo.exists?(from r in DocumentRevision, where: r.document_id == ^did)
    refute Repo.exists?(from e in RevisionEvent, where: e.document_id == ^did)
    assert {:error, :not_found} = Reads.show(access, id)
  end

  test "historical visibility does not qualify a pending-only link", %{
    access: access,
    actor: human
  } do
    assert {:ok, %{"id" => id}} = Content.register(access, attrs())

    fact =
      Repo.insert!(%Fact{
        type: :fact,
        actor_id: human.id,
        registered_at: DateTime.utc_now(),
        registered_via: %{}
      })

    revision =
      Repo.insert!(%FactRevision{
        fact_id: fact.id,
        subject: "Pending",
        proposed_via: %{actor_id: human.id, channel: "web"},
        statement: "Not effective",
        proposed_at: DateTime.utc_now()
      })

    fact |> Ecto.Changeset.change(pending_revision_id: revision.id) |> Repo.update!()
    assert {:ok, %{changed: true}} = Writes.set_knowledge(access, id, :fact, fact.id, true)
    narrow = Access.mcp(human, ~w(tool:case-show tool:fact-show tool:case-unlink_fact))
    assert {:ok, %{facts: []}} = Reads.show(narrow, id)
    assert {:error, :not_found} = Writes.set_knowledge(narrow, id, :fact, fact.id, false)
    assert {:ok, %{facts: [%{status: :pending, revision_id: rid}]}} = Reads.show(access, id)
    assert rid == revision.id
  end
end
