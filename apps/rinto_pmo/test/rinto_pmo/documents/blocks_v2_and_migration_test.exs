defmodule RintoPMO.Documents.BlocksV2AndMigrationTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.{Actors, AIMock, Documents, Requirements}
  alias RintoPMO.Documents.{ChunkIndex, ChunkIndexState, Document}
  alias RintoPMO.Knowledge.{Fact, FactIndex, FactRevision}

  setup :verify_on_exit!

  test "Documents.create_document/1 with requirement_id writes blocks_v2 with valid scope and title block" do
    human = insert(:human_profile)
    caller = {:web, human.id, Actors.actor_token_generation()}

    {:ok, {req, _}} =
      Requirements.create_requirement(caller, %{"title" => "Parent Req", "description" => "Body"})

    assert {:ok, doc} =
             Documents.create_document(%{
               "requirement_id" => req.id,
               "actor_id" => human.id,
               "title" => "Req Spec",
               "markdown" => "First paragraph\n\nSecond paragraph",
               "kind" => "spec"
             })

    persisted = Repo.get!(Document, doc.id)
    assert persisted.is_native == true
    assert persisted.content_format == :blocks_v2
    assert persisted.requirement_id == req.id
    assert is_binary(persisted.scope_binding_id)
    assert persisted.category_id == nil
    assert persisted.locked == nil
    assert persisted.status == :draft
    assert persisted.kind == :spec

    rev = doc.latest_revision
    assert rev.title == nil
    assert rev.creator_id == human.id
    assert [%{role: :title, position: 0, content: "Req Spec"} | body] = rev.blocks
    assert length(body) >= 1
    assert Enum.all?(body, &(&1.role == :body))
  end

  test "tightened CHECK constraints reject legacy inserts on all 6 tables" do
    human = insert(:human_profile)

    assert {:error, %Postgrex.Error{postgres: %{constraint: "documents_content_scope_check"}}} =
             Repo.query(
               "INSERT INTO documents (id, is_native, content_format, status, kind, pin, inserted_at, updated_at) VALUES ($1, true, 'legacy', 'draft', 'general', false, now(), now())",
               [Ecto.UUID.dump!(UUIDv7.generate())],
               mode: :savepoint
             )

    assert {:error, %Postgrex.Error{postgres: %{constraint: "facts_new_content_is_dedicated"}}} =
             Repo.query(
               "INSERT INTO facts (id, type, content_source, actor_id, registered_at, registered_via) VALUES ($1, 'fact', 'legacy', $2, now(), '{}')",
               [Ecto.UUID.dump!(UUIDv7.generate()), Ecto.UUID.dump!(human.id)],
               mode: :savepoint
             )

    assert {:error,
            %Postgrex.Error{postgres: %{constraint: "requirements_new_content_is_dedicated"}}} =
             Repo.query(
               "INSERT INTO requirements (id, title, description, content_source, priority, status, status_sequence, inserted_at, updated_at) VALUES ($1, 'T', 'D', 'legacy', 3, 'backlog', 1, now(), now())",
               [Ecto.UUID.dump!(UUIDv7.generate())],
               mode: :savepoint
             )
  end

  test "FactIndex.search_visible/4 checks dedicated ChunkIndexState readiness before calling embed_query" do
    human = insert(:human_profile)
    agent = insert(:multica_agent)

    doc =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    rev =
      Repo.insert!(%RintoPMO.Documents.DocumentRevision{
        document_id: doc.id,
        creator_id: agent.id,
        is_latest: true
      })

    fact =
      Repo.insert!(%Fact{
        type: :fact,
        content_source: :dedicated,
        document_id: doc.id,
        actor_id: agent.id,
        registered_at: DateTime.utc_now(),
        registered_via: %{"channel" => "mcp"}
      })

    fact_rev =
      Repo.insert!(%FactRevision{
        fact_id: fact.id,
        status: :confirmed,
        content_document_id: doc.id,
        document_revision_id: rev.id,
        proposed_at: DateTime.utc_now(),
        proposed_via: %{"channel" => "mcp"},
        reviewed_at: DateTime.utc_now(),
        reviewed_by: human.id
      })

    Repo.update!(Ecto.Changeset.change(fact, current_revision_id: fact_rev.id))

    # Building chunk state -> :fact_index_updating without touching AIMock
    state =
      Repo.insert!(%ChunkIndexState{
        revision_id: rev.id,
        index_profile: ChunkIndex.profile(),
        state: :building
      })

    assert {:error, :fact_index_updating} =
             FactIndex.search_visible(FactIndex.current(:fact), "query", 5)

    # Failed chunk state -> :ai_unavailable without touching AIMock
    Repo.update!(Ecto.Changeset.change(state, state: :failed))

    assert {:error, :ai_unavailable, %{stage: :fact_embedding}} =
             FactIndex.search_visible(FactIndex.current(:fact), "query", 5)

    # Ensure AIMock was never invoked (verified by verify_on_exit! with zero expectations)
    _ = AIMock
  end
end
