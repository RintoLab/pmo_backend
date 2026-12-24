defmodule RintoPMO.Documents.OwnerPolicyTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.{Actors, Cases, MCPCredentials, Requirements, Reviews}
  alias RintoPMO.Cases.{Access, Case}

  alias RintoPMO.Documents.{
    Document,
    DocumentBlock,
    DocumentRevision,
    NativeDocuments,
    OwnerPolicy
  }

  alias RintoPMO.Knowledge.{Fact, FactRevision}
  alias RintoPMO.MCPCredentials.Grants
  alias RintoPMO.Reviews.DocumentRevision, as: ReviewDocumentRevision
  alias RintoPMO.Reviews.{DraftBook, ReviewDocument}

  setup do
    human = insert(:human_profile)
    agent = insert(:multica_agent)
    web_caller = {:web, human.id, Actors.actor_token_generation()}
    %{human: human, agent: agent, web_caller: web_caller}
  end

  defp mcp_caller(manager, actor, keys) do
    entries =
      Enum.map(keys, fn key ->
        [kind, name] = String.split(key, ":", parts: 2)
        %{key: key, kind: kind, name: name}
      end)

    catalog = Grants.catalog(entries)

    request = %{
      intent: "issue",
      legacy: false,
      actor_id: actor.id,
      catalog_version: catalog.metadata.catalog_version,
      capability_keys: keys
    }

    {:ok, cred, _token} = MCPCredentials.issue(manager, request, catalog)
    {:mcp, actor.id, cred.id, MapSet.new(keys)}
  end

  defp insert_dedicated_doc(actor, title \\ "Title", body \\ "Body") do
    doc =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    rev =
      Repo.insert!(%DocumentRevision{document_id: doc.id, creator_id: actor.id, is_latest: true})

    Repo.insert!(%DocumentBlock{
      revision_id: rev.id,
      actor_id: actor.id,
      block_id: UUIDv7.generate(),
      role: :title,
      position: 0,
      content: title
    })

    Repo.insert!(%DocumentBlock{
      revision_id: rev.id,
      actor_id: actor.id,
      block_id: UUIDv7.generate(),
      role: :body,
      position: 1,
      content: body
    })

    {doc, rev}
  end

  test "resolves all 7 owner kinds, rejects orphan dedicated with 404, and flags multi-owner with content_integrity_error",
       c do
    # 1. native
    {:ok, native_doc} =
      NativeDocuments.create(c.human, %{
        "scope" => "native",
        "title" => "Native Doc",
        "markdown" => "hello"
      })

    assert {:ok, %{kind: :native}} = OwnerPolicy.resolve_owner(Repo, native_doc.id)

    # 2. requirement_document (native + requirement_id)
    req = insert(:requirement)

    req_doc =
      Repo.insert!(%Document{
        is_native: true,
        content_format: :blocks_v2,
        requirement_id: req.id,
        scope_binding_id: UUIDv7.generate(),
        status: :draft,
        kind: :spec
      })

    assert {:ok, %{kind: :requirement_document}} = OwnerPolicy.resolve_owner(Repo, req_doc.id)

    # 3. draft_book
    {:ok, book} = Reviews.create_review(%{"title" => "Book"})

    {:ok, draft_item} =
      DraftBook.create(c.web_caller, book.id, %{"title" => "Draft", "markdown" => "md"})

    db_doc_id = Repo.get!(ReviewDocument, draft_item.id).document_id
    assert {:ok, %{kind: :draft_book}} = OwnerPolicy.resolve_owner(Repo, db_doc_id)

    # 4. fact & 5. habit
    for type <- [:fact, :habit] do
      {doc, rev} = insert_dedicated_doc(c.human)

      fact =
        Repo.insert!(%Fact{
          type: type,
          content_source: :dedicated,
          document_id: doc.id,
          actor_id: c.agent.id,
          registered_at: DateTime.utc_now(),
          registered_via: %{"channel" => "mcp"}
        })

      Repo.insert!(%FactRevision{
        fact_id: fact.id,
        status: :confirmed,
        content_document_id: doc.id,
        document_revision_id: rev.id,
        proposed_at: DateTime.utc_now(),
        proposed_via: %{"channel" => "mcp"},
        reviewed_at: DateTime.utc_now(),
        reviewed_by: c.human.id
      })

      assert {:ok, %{kind: ^type}} = OwnerPolicy.resolve_owner(Repo, doc.id)
    end

    # 6. requirement_body
    {:ok, {created_req, _}} =
      Requirements.create_requirement(c.web_caller, %{
        "title" => "Req Body",
        "description" => "desc"
      })

    assert {:ok, %{kind: :requirement_body}} =
             OwnerPolicy.resolve_owner(Repo, created_req.document_id)

    # 7. case
    {:ok, created_case} =
      Cases.Content.register(Access.web(c.human), %{
        "request_id" => UUIDv7.generate(),
        "title" => "Case Title",
        "markdown" => "case body"
      })

    case_record = Repo.get!(Case, created_case["id"])
    assert {:ok, %{kind: :case}} = OwnerPolicy.resolve_owner(Repo, case_record.document_id)

    # Orphan dedicated -> :not_found
    {orphan_doc, _} = insert_dedicated_doc(c.human)
    assert {:error, :not_found} = OwnerPolicy.resolve_owner(Repo, orphan_doc.id)

    # Multi-owner corruption -> :content_integrity_error (HTTP 500)
    Repo.insert!(%Case{document_id: db_doc_id})

    assert {:error, :content_integrity_error} = OwnerPolicy.resolve_owner(Repo, db_doc_id)
  end

  test "anti-enumeration order returns 404 when MCP lacks version read access and 403 when lacking write action",
       c do
    {:ok, book} = Reviews.create_review(%{"title" => "Book"})

    {:ok, draft_item} =
      DraftBook.create(c.web_caller, book.id, %{"title" => "Draft", "markdown" => "v1"})

    item = Repo.get!(ReviewDocument, draft_item.id)
    rev1 = Repo.get_by!(ReviewDocumentRevision, document_id: item.id, version: 1)

    # Cross-domain MCP caller (no draft_book read grant) calling write -> 404, not 403
    no_read = mcp_caller(c.human, c.agent, ["tool:fact-show", "tool:fact-create_annotation"])

    assert {:error, :not_found} =
             OwnerPolicy.transact_write(
               no_read,
               item.document_id,
               rev1.document_revision_id,
               :create_annotation,
               fn _repo, _ctx -> {:ok, {:changed, :ok}} end
             )

    # Has read grant, lacks create grant -> 403
    read_only = mcp_caller(c.human, c.agent, ["tool:draft_book-show_document"])

    assert {:error, :forbidden} =
             OwnerPolicy.transact_write(
               read_only,
               item.document_id,
               rev1.document_revision_id,
               :create_annotation,
               fn _repo, _ctx -> {:ok, {:changed, :ok}} end
             )

    # Has read + create grant, lacks list_annotations read key -> post-commit returns :committed
    write_no_list =
      mcp_caller(c.human, c.agent, [
        "tool:draft_book-show_document",
        "tool:draft_book-create_annotation"
      ])

    assert {:ok, :committed} =
             OwnerPolicy.transact_write(
               write_no_list,
               item.document_id,
               rev1.document_revision_id,
               :create_annotation,
               fn _repo, _ctx -> {:ok, {:changed, %{secret: "entity"}}} end
             )

    # Archived book: REST returns :document_read_only, MCP returns :review_archived
    Repo.update!(Ecto.Changeset.change(book, archived_at: DateTime.utc_now()))

    assert {:error, :document_read_only} =
             OwnerPolicy.transact_write(
               c.web_caller,
               item.document_id,
               rev1.document_revision_id,
               :create_annotation,
               fn _repo, _ctx -> {:ok, {:changed, :ok}} end,
               error_mode: :rest
             )

    assert {:error, :review_archived} =
             OwnerPolicy.transact_write(
               write_no_list,
               item.document_id,
               rev1.document_revision_id,
               :create_annotation,
               fn _repo, _ctx -> {:ok, {:changed, :ok}} end,
               error_mode: :mcp
             )
  end

  test "case allows MCP exact revision read with case-show/case-get_revision and rejects MCP annotations with 403",
       c do
    {:ok, created_case} =
      Cases.Content.register(Access.web(c.human), %{
        "request_id" => UUIDv7.generate(),
        "title" => "Case Title",
        "markdown" => "case body"
      })

    case_record = Repo.get!(Case, created_case["id"])
    rev_id = created_case["revision_id"]

    case_mcp = mcp_caller(c.human, c.agent, ["tool:case-show"])

    assert {:ok, %{owner: %{kind: :case}}} =
             OwnerPolicy.authorize_read(case_mcp, case_record.document_id, rev_id, :read_revision)

    assert {:error, :forbidden} =
             OwnerPolicy.authorize_read(
               case_mcp,
               case_record.document_id,
               rev_id,
               :list_annotations
             )

    assert {:error, :forbidden} =
             OwnerPolicy.transact_write(
               case_mcp,
               case_record.document_id,
               rev_id,
               :create_annotation,
               fn _repo, _ctx -> {:ok, {:changed, :ok}} end
             )

    # Web human can read & write even when pending_delete is true
    Repo.update!(Ecto.Changeset.change(case_record, pending_delete: true))

    assert {:ok, %{ok: true}} =
             OwnerPolicy.transact_write(
               c.web_caller,
               case_record.document_id,
               rev_id,
               :create_annotation,
               fn _repo, _ctx -> {:ok, {:changed, %{ok: true}}} end
             )
  end
end
