defmodule RintoPMOWeb.MCP.DocumentToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.AnnotationsMock
  alias RintoPMO.Documents.NativeDocuments
  alias RintoPMO.DocumentsMock
  alias RintoPMO.LinksMock
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  @server All

  describe "document-list" do
    test "lists the document's own summary, passed through the shared filters" do
      revision = %{insert(:document_revision) | title: "Rollout"}
      document = %{revision.document | latest_revision: revision}

      expect(DocumentsMock, :list_documents, fn filter ->
        assert filter == %{status: :formal, requirement_id: "none"}
        [document]
      end)

      assert {:ok, %{documents: [row]}} =
               call(@server, "document-list", %{
                 "status" => "formal",
                 "requirement_id" => "none"
               })

      assert row["id"] == document.id
      assert row["title"] == "Rollout"
      assert row["status"] == nil
    end

    test "an id that is not one is refused like the REST API refuses it" do
    end
  end

  describe "document-create" do
    test "creates a draft from a body and a separate title, credited to the caller", %{
      current_actor: actor
    } do
      requirement = insert(:requirement)
      document = insert(:document, requirement_id: requirement.id)
      actor_id = actor.id

      expect(DocumentsMock, :create_document, fn attrs ->
        assert attrs["title"] == "Rollout"
        assert attrs["markdown"] == "# Rollout\n\nFirst"
        assert attrs["kind"] == "spec"
        assert attrs["actor_id"] == actor_id
        assert attrs["requirement_id"] == requirement.id
        refute Map.has_key?(attrs, "conversation_id")

        {:ok, document}
      end)

      assert {:ok, message} =
               call(@server, "document-create", %{
                 "title" => "Rollout",
                 "body" => "# Rollout\n\nFirst",
                 "kind" => "spec",
                 "requirement_id" => requirement.id
               })

      assert message == "created draft document #{document.id}"
    end

    test "a dry run reports the split and creates nothing" do
      expect(DocumentsMock, :preview_blocks, fn "# One\n\nfirst" ->
        {:ok, ["# One", "first"]}
      end)

      assert {:ok, text} =
               call(@server, "document-create", %{
                 "title" => "Rollout",
                 "body" => "# One\n\nfirst",
                 "dry_run" => true
               })

      assert text =~ "title: Rollout"
      assert text =~ "2 block(s), nothing created:"
      assert text =~ " 1. # One"
    end

    test "does not infer scope for a write" do
      assert refusal!(
               call(@server, "document-create", %{"title" => "Rollout", "body" => "The body"})
             ) =~ "intent_required"
    end

    test "rejects a blank document body" do
      assert refusal!(call(@server, "document-create", %{"title" => "Rollout", "body" => "  "})) =~
               "body has no content to write"
    end
  end

  describe "document-classify" do
    test "requirement purpose-only classification does not request an ownership change", c do
      stub_with(DocumentsMock, RintoPMO.Documents)
      req = insert(:requirement)

      {:ok, document} =
        RintoPMO.Documents.create_document(%{
          title: "Spec",
          kind: "spec",
          requirement_id: req.id,
          actor_id: c.human_actor.id
        })

      assert {:ok, message} =
               call(@server, "document-classify", %{
                 "document_id" => document.id,
                 "kind" => "rfc",
                 "scope" => "requirement",
                 "scope_binding_id" => document.scope_binding_id,
                 "base_revision_id" => document.latest_revision.id,
                 "expected_requirement_id" => req.id,
                 "expected_mode" => "direct",
                 "expected_status" => "draft"
               })

      assert message == "updated document metadata #{document.id}"
      assert RintoPMO.Documents.get_document!(document.id).kind == :rfc
    end

    test "independent native ownership requests are forbidden via document-classify", c do
      stub_with(DocumentsMock, RintoPMO.Documents)
      req = insert(:requirement)

      for condition <- [:clean, :draft, :consumed] do
        {:ok, doc} =
          RintoPMO.Documents.create_document(%{title: "Native", actor_id: c.human_actor.id})

        head = doc.latest_revision

        case condition do
          :draft ->
            RintoPMO.Repo.insert!(%RintoPMO.Documents.WorkingCopy{
              document_id: doc.id,
              base_revision_id: head.id,
              actor_id: c.current_actor.id,
              version: 1,
              body: %{"title" => "Retain me", "blocks" => []}
            })

          :consumed ->
            insert(:task, document_id: doc.id)

          :clean ->
            :ok
        end

        minimal = %{"document_id" => doc.id, "requirement_id" => req.id}
        assert refusal!(call(@server, "document-classify", minimal)) =~ "forbidden"

        observed =
          Map.merge(minimal, %{
            "scope" => "native",
            "scope_binding_id" => doc.scope_binding_id,
            "expected_requirement_id" => nil,
            "base_revision_id" => head.id,
            "expected_mode" => "direct"
          })

        assert refusal!(call(@server, "document-classify", observed)) =~ "forbidden"
        stored = RintoPMO.Documents.get_document!(doc.id)
        assert stored.requirement_id == nil and stored.latest_revision.id == head.id
      end
    end

    test "does not admit a D2 independent document through the legacy tool", c do
      stub_with(DocumentsMock, RintoPMO.Documents)
      req = insert(:requirement)

      {:ok, doc} =
        NativeDocuments.create(c.human_actor, %{
          "scope" => "native",
          "title" => "Independent",
          "markdown" => "Private fixture"
        })

      assert refusal!(
               call(@server, "document-classify", %{
                 "document_id" => doc.id,
                 "scope" => "native",
                 "scope_binding_id" => doc.scope_binding_id,
                 "base_revision_id" => doc.latest_revision.id,
                 "expected_requirement_id" => nil,
                 "expected_mode" => "direct",
                 "requirement_id" => req.id
               })
             ) =~ "forbidden"

      assert RintoPMO.Documents.get_document!(doc.id).requirement_id == nil
    end

    test "needs something to classify" do
      assert refusal!(call(@server, "document-classify", %{"document_id" => UUIDv7.generate()})) =~
               "pass kind or requirement_id"
    end
  end

  describe "annotations" do
    test "document-list_annotations lists the notes still open on a block" do
      document = insert(:document)
      annotation = insert(:annotation, document: document)
      block_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(AnnotationsMock, :list_annotations, fn ^document, filter ->
        assert filter == %{block_id: block_id, confirmed: false}
        [annotation]
      end)

      assert {:ok, %{annotations: [row]}} =
               call(@server, "document-list_annotations", %{
                 "document_id" => document.id,
                 "block_id" => block_id,
                 "confirmed" => false
               })

      assert row["id"] == annotation.id
      assert row["content"] == annotation.content
    end

    test "document-get_annotation reads one thread in full" do
      document = insert(:document)
      annotation = %{insert(:annotation, document: document) | replies: []}

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(AnnotationsMock, :get_annotation!, fn ^document, id ->
        assert id == annotation.id
        annotation
      end)

      assert {:ok, shown} =
               call(@server, "document-get_annotation", %{
                 "document_id" => document.id,
                 "annotation_id" => annotation.id
               })

      assert shown["id"] == annotation.id
      assert shown["replies"] == []
    end

    test "document-create_annotation says where the note landed", %{current_actor: actor} do
      document = insert(:document)
      annotation = %{insert(:annotation, document: document) | block_id: nil}
      actor_id = actor.id

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(AnnotationsMock, :create_annotation, fn ^document, attrs ->
        assert attrs["content"] == "This is wrong."
        assert attrs["actor_id"] == actor_id
        refute Map.has_key?(attrs, "conversation_id")
        {:ok, annotation}
      end)

      assert {:ok, message} =
               call(@server, "document-create_annotation", %{
                 "document_id" => document.id,
                 "body" => "This is wrong."
               })

      assert message == "#{annotation.id}  about the document as a whole"
    end

    test "document-create_annotation reports a block that is no longer there" do
      document = insert(:document)
      annotation = %{insert(:annotation, document: document) | block_id: nil}
      block_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)
      expect(AnnotationsMock, :create_annotation, fn ^document, _attrs -> {:ok, annotation} end)

      assert {:ok, message} =
               call(@server, "document-create_annotation", %{
                 "document_id" => document.id,
                 "body" => "This is wrong.",
                 "block_id" => block_id
               })

      assert message =~ "unanchored -- the block you named is not in this document"
    end

    test "document-reply_annotation writes one reply and says which note carries it" do
      document = insert(:document)
      annotation = insert(:annotation, document: document)
      reply = insert(:annotation_reply, annotation: annotation)
      conversation_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(AnnotationsMock, :get_annotation!, fn ^document, _id -> annotation end)

      expect(AnnotationsMock, :create_reply, fn ^annotation, attrs ->
        assert attrs["content"] == "Fixed."
        refute Map.has_key?(attrs, "conversation_id")
        {:ok, reply}
      end)

      assert {:ok, message} =
               call(
                 @server,
                 "document-reply_annotation",
                 %{
                   "document_id" => document.id,
                   "annotation_id" => annotation.id,
                   "body" => "Fixed."
                 },
                 caller(conversation_id)
               )

      assert message == "replied to #{annotation.id}  #{reply.id}"
    end
  end

  describe "document-list_backlinks" do
    test "groups what cites the document" do
      document = insert(:document)
      id = document.id

      expect(LinksMock, :backlinks, fn reference ->
        assert reference.type == "document"
        assert reference.key == id

        source_id = UUIDv7.generate()

        [
          %{
            source_type: "task",
            source_id: source_id,
            document_id: nil,
            document_title: nil,
            title: "Move the rollout",
            excerpt: "See the rollout plan.",
            label: "rollout plan",
            position: 0,
            archived: false
          }
        ]
      end)

      assert {:ok, answer} = call(@server, "document-list_backlinks", %{"document_id" => id})
      assert answer["total"] == 1
      assert [%{"source_type" => "task", "count" => 1, "entries" => [entry]}] = answer["groups"]
      assert entry["label"] == "rollout plan"
    end
  end
end
