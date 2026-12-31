defmodule RintoPMO.Documents.DocumentLabelsPolicyTest do
  use RintoPMO.DataCase, async: false

  import Ecto.Query

  alias RintoPMO.Actors
  alias RintoPMO.Cases.{Access, Case, Content, Writes}
  alias RintoPMO.Documents
  alias RintoPMO.Documents.{ChunkIndexState, Document, NativeDocuments, ScopeTransfer}
  alias RintoPMO.Knowledge.{Fact, Labels, Manuscripts}
  alias RintoPMO.Links.Link
  alias RintoPMO.MCPCredentials
  alias RintoPMO.Properties
  alias RintoPMO.Requirements
  alias RintoPMO.Reviews
  alias RintoPMO.Reviews.DraftBook

  @all_published MapSet.new(~w(
    tool:document-show tool:document-get_content tool:document-get_labels
    tool:document-bind_label tool:document-unbind_label
    tool:draft_book-show_document tool:draft_book-list_documents
    tool:draft_book-document_create tool:draft_book-list_revisions tool:draft_book-get_revision
    tool:fact-show tool:fact-register tool:habit-show tool:habit-register
    tool:case-show tool:case-get_revision
    resource_template:rinto://document/{id}
    resource_template:rinto://draft_book/{id}
    resource_template:rinto://requirement/{id}
    resource_template:rinto://fact/{id}
    resource_template:rinto://habit/{id}
    resource_template:rinto://case/{id}
    permission:draft_book-document_label_bind permission:draft_book-document_label_unbind
    permission:fact-document_label_bind permission:fact-document_label_unbind
    permission:habit-document_label_bind permission:habit-document_label_unbind
    permission:requirement-document_label_bind permission:requirement-document_label_unbind
    permission:case-document_label_bind permission:case-document_label_unbind
  ))

  setup do
    owner = insert(:human_profile, name: "Owner")
    agent = insert(:multica_agent, name: "Agent")
    web = {:web, owner.id, Actors.actor_token_generation()}

    {:ok, %{options: [selected, design]}} =
      Properties.create_property(
        %{
          "name" => "Selection",
          "options" => [%{"value" => "Selected"}, %{"value" => "Design"}]
        },
        %{actor_id: owner.id, channel: "test"}
      )

    %{owner: owner, agent: agent, web: web, selected: selected, design: design}
  end

  defp mcp_caller(actor, keys, published \\ @all_published) do
    cred =
      Repo.insert!(%MCPCredentials.Credential{
        actor_id: actor.id,
        issued_by_id: actor.id,
        digest: :crypto.hash(:sha256, UUIDv7.generate()),
        capability_keys: keys
      })

    {{:mcp, actor.id, cred.id, published}, cred}
  end

  defp create_draft_book_doc!(web) do
    {:ok, book} = Reviews.create_review(%{"title" => "Book"})

    {:ok, item} =
      DraftBook.create(web, book.id, %{"title" => "Candidate A", "markdown" => "Body A"})

    {book, item, item.document_id}
  end

  defp create_knowledge!(agent, type) do
    {caller, _} = mcp_caller(agent, ["tool:#{type}-register"])

    {:ok, receipt} =
      Manuscripts.register(caller, type, %{
        "title" => "Title #{type}",
        "markdown" => "Body #{type}",
        "request_id" => UUIDv7.generate()
      })

    fact = Repo.get!(Fact, receipt["id"])
    {fact, fact.document_id}
  end

  defp create_case!(owner) do
    {:ok, receipt} =
      Content.register(Access.web(owner), %{
        "title" => "Case Title",
        "markdown" => "Case Body",
        "request_id" => UUIDv7.generate()
      })

    record = Repo.get!(Case, receipt["id"])
    {record, record.document_id}
  end

  describe "all 7 owner kinds: isolation, archival, completed/pending_delete, and zero side effects" do
    test "web can bind/read/unbind on all 7 owner kinds; resource labels stay independent; no links/chunks written",
         %{owner: owner, agent: agent, web: web, selected: selected, design: design} do
      {:ok, native} =
        NativeDocuments.create(owner, %{
          "scope" => "native",
          "title" => "Native",
          "markdown" => "Body"
        })

      req = insert(:requirement, title: "Req")

      {:ok, req_doc} =
        Documents.create_document(%{
          title: "Legacy Attached",
          markdown: "Body",
          requirement_id: req.id,
          actor_id: owner.id
        })

      {book, _item, book_doc_id} = create_draft_book_doc!(web)
      {fact, fact_doc_id} = create_knowledge!(agent, :fact)
      {habit, habit_doc_id} = create_knowledge!(agent, :habit)
      {kase, case_doc_id} = create_case!(owner)

      # Bind same label on resource side for Requirement, Fact, Habit, Case
      assert {:ok, _} = Labels.bind(:requirement, req.id, {:id, selected.id})
      assert {:ok, _} = Labels.bind(:fact, fact.id, {:id, selected.id})
      assert {:ok, _} = Labels.bind(:habit, habit.id, {:id, selected.id})
      assert {:ok, _} = Writes.set_label(Access.web(owner), kase.id, selected.id, true)

      links_before = Repo.aggregate(Link, :count)
      chunks_before = Repo.aggregate(ChunkIndexState, :count)

      # Completed (unarchived) draft book and pending_delete case remain writable
      {:ok, _} = Reviews.update_review(book.id, %{"status" => "completed"})
      {:ok, _} = Writes.mark(Access.web(owner), kase.id, true, UUIDv7.generate())

      for doc_id <- [
            native.id,
            req_doc.id,
            req.document_id,
            book_doc_id,
            fact_doc_id,
            habit_doc_id,
            case_doc_id
          ] do
        assert {:ok, %{labels: [], writable: true}} = Labels.read_document(web, doc_id)
        assert {:ok, %{id: lid}} = Labels.bind_document(web, doc_id, selected.id)
        assert lid == selected.id
        # Idempotent bind
        assert {:ok, %{id: ^lid}} = Labels.bind_document(web, doc_id, selected.id)
        assert {:ok, %{labels: [%{id: ^lid}], writable: true}} = Labels.read_document(web, doc_id)
        assert {:ok, %{unbound: true}} = Labels.unbind_document(web, doc_id, selected.id)
        # Idempotent unbind
        assert {:ok, %{unbound: false}} = Labels.unbind_document(web, doc_id, selected.id)
        assert {:ok, %{labels: [], writable: true}} = Labels.read_document(web, doc_id)
      end

      # Unbinding document labels did NOT remove resource-level bindings
      assert {:ok, [%{id: rid}]} = Labels.list_for(:requirement, req.id)
      assert rid == selected.id
      assert {:ok, [%{id: fid}]} = Labels.list_for(:fact, fact.id)
      assert fid == selected.id
      assert {:ok, [%{id: hid}]} = Labels.list_for(:habit, habit.id)
      assert hid == selected.id
      assert {:ok, [%{id: cid}]} = RintoPMO.Cases.Reads.labels(kase.id)
      assert cid == selected.id

      # Batch read helper returns grouped map
      assert {:ok, _} = Labels.bind_document(web, book_doc_id, design.id)
      batch = Labels.list_document_labels_batch(Repo, [book_doc_id, case_doc_id])
      assert [%{id: did}] = batch[book_doc_id]
      assert did == design.id
      assert Map.get(batch, case_doc_id, []) == []

      # Zero side effects on links and chunk index states
      assert Repo.aggregate(Link, :count) == links_before
      assert Repo.aggregate(ChunkIndexState, :count) == chunks_before
    end

    test "archived hosts return real labels with writable=false and reject writes with rest/mcp codes",
         %{owner: owner, agent: agent, web: web, selected: selected} do
      {book, _item, book_doc_id} = create_draft_book_doc!(web)
      {fact, fact_doc_id} = create_knowledge!(agent, :fact)
      req = insert(:requirement, title: "Req Archive", status: :done)

      assert {:ok, _} = Labels.bind_document(web, book_doc_id, selected.id)
      assert {:ok, _} = Labels.bind_document(web, fact_doc_id, selected.id)
      assert {:ok, _} = Labels.bind_document(web, req.document_id, selected.id)

      {:ok, _} = Reviews.set_archived(book.id, true)

      Repo.update_all(from(f in Fact, where: f.id == ^fact.id),
        set: [
          pending_revision_id: nil,
          archived_at: DateTime.utc_now(),
          archived_by: owner.id,
          archived_via: %{"actor_id" => owner.id, "channel" => "test"}
        ]
      )

      {:ok, _} = Requirements.archive_requirement(Repo.get!(Requirements.Requirement, req.id))

      for doc_id <- [book_doc_id, fact_doc_id, req.document_id] do
        assert {:ok, %{labels: [%{id: lid}], writable: false}} = Labels.read_document(web, doc_id)
        assert lid == selected.id

        assert {:error, :document_read_only} =
                 Labels.bind_document(web, doc_id, selected.id, error_mode: :rest)
      end

      {mcp_book, _} =
        mcp_caller(agent, [
          "tool:draft_book-show_document",
          "tool:document-get_labels",
          "permission:draft_book-document_label_bind"
        ])

      assert {:ok, %{labels: [_], writable: false}} = Labels.read_document(mcp_book, book_doc_id)

      assert {:error, :review_archived} =
               Labels.bind_document(mcp_book, book_doc_id, selected.id, error_mode: :mcp)

      {mcp_fact, _} =
        mcp_caller(agent, [
          "tool:fact-show",
          "tool:document-get_labels",
          "permission:fact-document_label_bind"
        ])

      assert {:error, :fact_archived} =
               Labels.bind_document(mcp_fact, fact_doc_id, selected.id, error_mode: :mcp)

      {mcp_req, _} =
        mcp_caller(agent, [
          "resource_template:rinto://requirement/{id}",
          "tool:document-get_labels",
          "permission:requirement-document_label_bind"
        ])

      assert {:error, :requirement_read_only} =
               Labels.bind_document(mcp_req, req.document_id, selected.id, error_mode: :mcp)
    end
  end

  describe "integrity guards: orphan, Case pointing to native, and multi-owner" do
    test "orphan dedicated document returns not_found; Case pointing to native or shared dedicated returns content_integrity_error",
         %{owner: owner, web: web, selected: selected} do
      orphan = Repo.insert!(Document.new_dedicated())
      assert {:error, :not_found} = Labels.read_document(web, orphan.id)
      assert {:error, :not_found} = Labels.bind_document(web, orphan.id, selected.id)

      # Case illegally referencing a native document -> content_integrity_error
      {:ok, native} =
        NativeDocuments.create(owner, %{
          "scope" => "native",
          "title" => "Native",
          "markdown" => "Body"
        })

      Repo.insert!(%Case{document_id: native.id})
      assert {:error, :content_integrity_error} = Labels.read_document(web, native.id)

      assert {:error, :content_integrity_error} =
               Labels.bind_document(web, native.id, selected.id)

      # Multi-owner dedicated document (DraftBook + Case) -> content_integrity_error
      {_book, _item, book_doc_id} = create_draft_book_doc!(web)
      Repo.insert!(%Case{document_id: book_doc_id})
      assert {:error, :content_integrity_error} = Labels.read_document(web, book_doc_id)

      assert {:error, :content_integrity_error} =
               Labels.bind_document(web, book_doc_id, selected.id)
    end
  end

  describe "MCP authorization rules, unpublished shared tool, and transfer/revocation boundaries" do
    test "non-native requires object read before write key; history-only does not grant read; Fact/Habit are isolated",
         %{agent: agent, web: web, selected: selected} do
      {_book, _item, book_doc_id} = create_draft_book_doc!(web)
      {_fact, fact_doc_id} = create_knowledge!(agent, :fact)
      {_habit, habit_doc_id} = create_knowledge!(agent, :habit)

      # History-only grant cannot read or write draft book document labels -> not_found
      {history_only, _} =
        mcp_caller(agent, [
          "tool:draft_book-get_revision",
          "tool:document-get_labels",
          "permission:draft_book-document_label_bind"
        ])

      assert {:error, :not_found} = Labels.read_document(history_only, book_doc_id)

      assert {:error, :not_found} =
               Labels.bind_document(history_only, book_doc_id, selected.id, error_mode: :mcp)

      # Has read key, missing write key -> forbidden (even before label existence check!)
      {read_only, _} =
        mcp_caller(agent, ["tool:draft_book-show_document", "tool:document-get_labels"])

      assert {:ok, %{writable: false}} = Labels.read_document(read_only, book_doc_id)

      assert {:error, :forbidden} =
               Labels.bind_document(read_only, book_doc_id, UUIDv7.generate(), error_mode: :mcp)

      # Fact grants cannot read or write Habit document
      {fact_caller, _} =
        mcp_caller(agent, [
          "tool:fact-show",
          "tool:document-get_labels",
          "permission:fact-document_label_bind"
        ])

      assert {:error, :not_found} = Labels.read_document(fact_caller, habit_doc_id)

      assert {:error, :not_found} =
               Labels.bind_document(fact_caller, habit_doc_id, selected.id, error_mode: :mcp)

      # Fact caller works on Fact document
      assert {:ok, %{writable: true}} = Labels.read_document(fact_caller, fact_doc_id)

      assert {:ok, %{id: lid}} =
               Labels.bind_document(fact_caller, fact_doc_id, selected.id, error_mode: :mcp)

      assert lid == selected.id

      # Bind-only caller cannot unbind
      assert {:error, :forbidden} =
               Labels.unbind_document(fact_caller, fact_doc_id, selected.id, error_mode: :mcp)
    end

    test "unpublishing shared write tool makes writable=false and refuses write even when domain permission key remains",
         %{agent: agent, web: web, selected: selected} do
      {_book, _item, book_doc_id} = create_draft_book_doc!(web)

      published_without_bind = MapSet.delete(@all_published, "tool:document-bind_label")

      {caller, _} =
        mcp_caller(
          agent,
          [
            "tool:draft_book-show_document",
            "tool:document-get_labels",
            "permission:draft_book-document_label_bind"
          ],
          published_without_bind
        )

      assert {:ok, %{writable: false}} = Labels.read_document(caller, book_doc_id)

      assert {:error, :forbidden} =
               Labels.bind_document(caller, book_doc_id, selected.id, error_mode: :mcp)
    end

    test "legacy native bind key works without object read on unattached native doc, but is blocked after transfer to requirement",
         %{owner: owner, agent: agent, selected: selected} do
      {:ok, native} =
        NativeDocuments.create(owner, %{
          "scope" => "native",
          "title" => "Native Compat",
          "markdown" => "Body"
        })

      # Legacy credential: only tool:document-bind_label, no document-show
      {legacy_only_bind, _} = mcp_caller(agent, ["tool:document-bind_label"])

      {legacy_with_show, _} =
        mcp_caller(agent, ["tool:document-bind_label", "tool:document-show"])

      assert {:ok, _} =
               Labels.bind_document(legacy_only_bind, native.id, selected.id, error_mode: :mcp)

      req = insert(:requirement, title: "Target")

      {:ok, _} =
        ScopeTransfer.perform(native.id, owner, %{
          "scope" => "native",
          "scope_binding_id" => native.scope_binding_id,
          "base_revision_id" => native.latest_revision.id,
          "expected_requirement_id" => nil,
          "expected_mode" => "direct",
          "requirement_id" => req.id,
          "kind" => "spec"
        })

      # After transfer: no object read -> not_found; has object read but no requirement write key -> forbidden
      assert {:error, :not_found} =
               Labels.bind_document(legacy_only_bind, native.id, selected.id, error_mode: :mcp)

      assert {:error, :forbidden} =
               Labels.bind_document(legacy_with_show, native.id, selected.id, error_mode: :mcp)
    end

    test "revoked credential before write makes zero changes; post-commit revocation returns committed vs forbidden",
         %{agent: agent, web: web, selected: selected} do
      {_book, _item, book_doc_id} = create_draft_book_doc!(web)

      {caller, cred} =
        mcp_caller(agent, [
          "tool:draft_book-show_document",
          "permission:draft_book-document_label_bind"
        ])

      # Revoke credential before write -> unauthorized, zero changes
      Repo.update_all(
        from(c in MCPCredentials.Credential, where: c.id == ^cred.id),
        set: [digest: nil, revoked_at: DateTime.utc_now(), revoked_by_id: agent.id]
      )

      assert {:error, :unauthorized} =
               Labels.bind_document(caller, book_doc_id, selected.id, error_mode: :mcp)

      assert Labels.list_document_labels(Repo, book_doc_id) == []

      # Simulate revocation happening between transaction commit and post-commit recheck
      {caller2, cred2} =
        mcp_caller(agent, [
          "tool:draft_book-show_document",
          "permission:draft_book-document_label_bind"
        ])

      assert {:ok, %{result: "committed"}} =
               RintoPMO.Documents.OwnerPolicy.transact_document_label_write(
                 caller2,
                 book_doc_id,
                 :bind,
                 fn repo, owner_info ->
                   {:ok, res} =
                     Labels.bind_document_locked(repo, owner_info.document.id, selected.id)

                   # Revoke inside same tx so post-commit independent read observes revocation
                   repo.update_all(
                     from(c in MCPCredentials.Credential, where: c.id == ^cred2.id),
                     set: [digest: nil, revoked_at: DateTime.utc_now(), revoked_by_id: agent.id]
                   )

                   {:ok, res}
                 end,
                 error_mode: :mcp
               )

      # Unchanged bind with revocation -> forbidden (not committed)
      {caller3, cred3} =
        mcp_caller(agent, [
          "tool:draft_book-show_document",
          "permission:draft_book-document_label_bind"
        ])

      assert {:error, :forbidden} =
               RintoPMO.Documents.OwnerPolicy.transact_document_label_write(
                 caller3,
                 book_doc_id,
                 :bind,
                 fn repo, owner_info ->
                   {:ok, res} =
                     Labels.bind_document_locked(repo, owner_info.document.id, selected.id)

                   repo.update_all(
                     from(c in MCPCredentials.Credential, where: c.id == ^cred3.id),
                     set: [digest: nil, revoked_at: DateTime.utc_now(), revoked_by_id: agent.id]
                   )

                   {:ok, res}
                 end,
                 error_mode: :mcp
               )
    end
  end
end
