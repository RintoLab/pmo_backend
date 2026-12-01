defmodule RintoPMOWeb.MCP.DocumentToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.AnnotationsMock
  alias RintoPMO.DocumentsMock
  alias RintoPMO.LinksMock
  alias RintoPMOWeb.MCP.Toolsets

  @server Toolsets.server(:all)

  describe "doc_list" do
    test "lists the document's own summary, passed through the shared filters" do
      revision = insert(:document_revision, title: "Rollout")
      document = %{revision.document | latest_revision: revision}
      project_id = document.project_id

      expect(DocumentsMock, :list_documents, fn filter ->
        assert filter == %{project: project_id, status: :formal, requirement_id: "none"}
        [document]
      end)

      assert {:ok, %{documents: [row]}} =
               call(@server, "doc_list", %{
                 "project_id" => project_id,
                 "status" => "formal",
                 "requirement_id" => "none"
               })

      assert row["id"] == document.id
      assert row["title"] == "Rollout"
      assert row["status"] == "draft"
      assert row["project_id"] == project_id
    end

    test "an id that is not one is refused like the REST API refuses it" do
      assert refusal!(call(@server, "doc_list", %{"project_id" => "nope"})) ==
               "server returned 400 (bad_request): The request is invalid.\n  project_id: is invalid"
    end
  end

  describe "doc_show" do
    setup do
      document = insert(:document)
      revision = insert(:document_revision, document: document, title: "Rollout")

      blocks = [
        insert(:document_block, revision: revision, position: 0, content: "## One\n\nFirst"),
        insert(:document_block, revision: revision, position: 1, content: "## Two\n\nSecond")
      ]

      %{document: %{document | latest_revision: %{revision | blocks: blocks}}, blocks: blocks}
    end

    test "prints the committed text with what a proposal needs to name", %{
      document: document,
      blocks: [first, _second]
    } do
      expect(DocumentsMock, :get_document!, fn _id -> document end)

      assert {:ok, text} =
               call(@server, "doc_show", %{"document_id" => document.id, "with_block_ids" => true})

      assert text =~ ~r/\A# Rollout\n\n/
      assert text =~ "<!-- project_id: #{document.project_id} -->"
      assert text =~ "<!-- base_revision_id: #{document.latest_revision.id} -->"
      assert text =~ "[#{first.block_id}]\n## One\n\nFirst\n\n["
    end

    test "the working view needs a topic" do
      assert refusal!(
               call(@server, "doc_show", %{"document_id" => UUIDv7.generate(), "working" => true})
             ) =~
               "a working copy belongs to a topic"
    end

    test "the working view takes the topic from the arguments when the connection has none", %{
      document: document
    } do
      conversation_id = insert(:conversation).id
      revision_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(DocumentsMock, :conversation_document_view, fn ^document, ^conversation_id ->
        {:ok,
         %{
           revision_id: revision_id,
           title: "Rollout",
           blocks: [
             %{
               block_id: UUIDv7.generate(),
               position: 0,
               content: "Mine",
               proposal_id: UUIDv7.generate(),
               proposed?: true,
               other_proposals: 2
             }
           ],
           unapplicable: []
         }}
      end)

      assert {:ok, text} =
               call(@server, "doc_show", %{
                 "document_id" => document.id,
                 "working" => true,
                 "topic_id" => conversation_id
               })

      assert text ==
               """
               # Rollout

               <!-- base_revision_id: #{revision_id} -->

               * your topic's proposal, not the committed text
               ! 2 other topic(s) also want this block changed
               Mine\
               """
    end
  end

  describe "doc_create" do
    test "creates a draft from a body and a separate title, credited to the caller", %{
      current_actor: actor
    } do
      document = insert(:document)
      actor_id = actor.id

      expect(DocumentsMock, :create_document, fn attrs ->
        assert attrs["title"] == "Rollout"
        assert attrs["markdown"] == "# Rollout\n\nFirst"
        assert attrs["kind"] == "spec"
        assert attrs["actor_id"] == actor_id
        refute Map.has_key?(attrs, "conversation_id")

        {:ok, document}
      end)

      assert {:ok, message} =
               call(@server, "doc_create", %{
                 "title" => "Rollout",
                 "body" => "# Rollout\n\nFirst",
                 "kind" => "spec"
               })

      assert message == "created draft document #{document.id}"
    end

    test "inside a topic the document is signed as the topic's" do
      conversation_id = UUIDv7.generate()
      document = insert(:document)

      expect(DocumentsMock, :create_document, fn attrs ->
        assert attrs["conversation_id"] == conversation_id
        {:ok, document}
      end)

      assert {:ok, _message} =
               call(
                 @server,
                 "doc_create",
                 %{"title" => "Rollout", "body" => "x"},
                 caller(conversation_id)
               )
    end

    test "a dry run reports the split and creates nothing" do
      expect(DocumentsMock, :preview_blocks, fn "# One\n\nfirst" ->
        {:ok, ["# One", "first"]}
      end)

      assert {:ok, text} =
               call(@server, "doc_create", %{
                 "title" => "Rollout",
                 "body" => "# One\n\nfirst",
                 "dry_run" => true
               })

      assert text =~ "title: Rollout"
      assert text =~ "2 block(s), nothing created:"
      assert text =~ " 1. # One"
    end

    test "a blank body is refused here, as the CLI refuses it" do
      assert refusal!(call(@server, "doc_create", %{"title" => "Rollout", "body" => "  "})) =~
               "body has no content to write"
    end
  end

  describe "doc_classify" do
    test "changes purpose and ownership without touching the text" do
      document = insert(:document)

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(DocumentsMock, :update_document_metadata, fn ^document, attrs ->
        assert attrs == %{"kind" => "rfc", "requirement_id" => nil}
        {:ok, document}
      end)

      assert {:ok, message} =
               call(@server, "doc_classify", %{
                 "document_id" => document.id,
                 "kind" => "rfc",
                 "requirement_id" => "none"
               })

      assert message == "updated document metadata #{document.id}"
    end

    test "needs something to classify" do
      assert refusal!(call(@server, "doc_classify", %{"document_id" => UUIDv7.generate()})) =~
               "pass kind or requirement_id"
    end
  end

  describe "doc_propose" do
    test "submits a proposal without a topic or Agent binding" do
      document = insert(:document)
      proposal = insert(:block_proposal, document: document, conversation: nil)
      expect(DocumentsMock, :get_document!, fn _ -> document end)

      expect(DocumentsMock, :propose_title, fn ^document, attrs ->
        assert is_nil(attrs["conversation_id"])
        assert attrs["content"] == "Independent title"

        {:ok,
         %{
           proposals: [proposal],
           summary: %{changed: 1, added: 0, removed: 0, moved: 0},
           superseded: [],
           contended: []
         }}
      end)

      assert {:ok, report} =
               call(@server, "doc_propose", %{
                 "document_id" => document.id,
                 "base_revision_id" => UUIDv7.generate(),
                 "title" => "Independent title"
               })

      assert report =~ proposal.id
    end

    test "needs exactly one of the three inputs" do
      args = %{
        "document_id" => UUIDv7.generate(),
        "base_revision_id" => UUIDv7.generate(),
        "title" => "New",
        "body" => "x"
      }

      assert refusal!(call(@server, "doc_propose", args, caller(UUIDv7.generate()))) =~
               "nothing to propose"
    end

    test "proposes one block as the topic, and names what came back" do
      document = insert(:document)
      proposal = insert(:block_proposal, document: document, content: "## Two, tighter")
      conversation_id = UUIDv7.generate()
      base_revision_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(DocumentsMock, :propose_block, fn ^document, attrs ->
        assert attrs == %{
                 "conversation_id" => conversation_id,
                 "change_summary" => "Tighten",
                 "content" => "## Two, tighter",
                 "base_revision_id" => base_revision_id,
                 "block_id" => proposal.block_id
               }

        {:ok,
         %{
           proposals: [proposal],
           summary: %{changed: 1, added: 0, removed: 0, moved: 0},
           superseded: [],
           contended: []
         }}
      end)

      assert {:ok, report} =
               call(
                 @server,
                 "doc_propose",
                 %{
                   "document_id" => document.id,
                   "base_revision_id" => base_revision_id,
                   "block_id" => proposal.block_id,
                   "body" => "## Two, tighter",
                   "change_summary" => "Tighten"
                 },
                 caller(conversation_id)
               )

      assert report =~ ~r/^proposed \w+ update #{proposal.id}, awaiting review$/m
      assert report =~ "  1 changed, 0 added, 0 removed, 0 moved"
    end
  end

  describe "doc_proposals" do
    test "lists a document's proposals as summaries, not their text" do
      document = insert(:document)
      proposal = insert(:block_proposal, document: document, content: "Tighter")
      revision_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(DocumentsMock, :review_proposals, fn ^document, filter ->
        assert filter == %{}

        {:ok,
         %{
           proposals: [
             %{
               proposal: proposal,
               state: :applicable,
               reason: nil,
               adopted: false,
               adoption_stale: false,
               conflicting_proposal_ids: [],
               current_revision_id: revision_id
             }
           ],
           current_revision_id: revision_id
         }}
      end)

      assert {:ok, %{proposals: [row], current_revision_id: ^revision_id}} =
               call(@server, "doc_proposals", %{"document_id" => document.id})

      assert row["id"] == proposal.id
      assert row["state"] == "applicable"
      refute Map.has_key?(row, "content")
    end

    test "mine is the topic's own proposals, and needs a topic" do
      document = insert(:document)
      conversation_id = UUIDv7.generate()
      revision_id = UUIDv7.generate()

      assert refusal!(
               call(@server, "doc_proposals", %{"document_id" => document.id, "mine" => true})
             ) =~
               "mine belongs to a topic"

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(DocumentsMock, :review_proposals, fn ^document, filter ->
        assert filter == %{conversation_id: conversation_id}
        {:ok, %{proposals: [], current_revision_id: revision_id}}
      end)

      assert {:ok, _answer} =
               call(
                 @server,
                 "doc_proposals",
                 %{"document_id" => document.id, "mine" => true},
                 caller(conversation_id)
               )
    end
  end

  describe "doc_proposal" do
    test "shows one proposal with the text it wants" do
      document = insert(:document)
      proposal = insert(:block_proposal, document: document, content: "Tighter")
      revision_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(DocumentsMock, :review_proposals, fn ^document, filter ->
        assert filter == %{id: proposal.id}

        {:ok,
         %{
           proposals: [
             %{
               proposal: proposal,
               state: :applicable,
               reason: nil,
               adopted: false,
               adoption_stale: false,
               conflicting_proposal_ids: [],
               current_revision_id: revision_id
             }
           ],
           current_revision_id: revision_id
         }}
      end)

      assert {:ok, shown} =
               call(@server, "doc_proposal", %{
                 "document_id" => document.id,
                 "proposal_id" => proposal.id
               })

      assert shown["id"] == proposal.id
      assert shown["content"] == "Tighter"
      assert shown["state"] == "applicable"
    end

    test "a proposal that is not there is a 404" do
      document = insert(:document)

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(DocumentsMock, :review_proposals, fn ^document, _filter ->
        {:ok, %{proposals: [], current_revision_id: UUIDv7.generate()}}
      end)

      assert refusal!(
               call(@server, "doc_proposal", %{
                 "document_id" => document.id,
                 "proposal_id" => UUIDv7.generate()
               })
             ) =~ "server returned 404 (not_found)"
    end
  end

  describe "doc_contentions" do
    test "lists the pairs that cannot both stand" do
      document = insert(:document)
      ids = [UUIDv7.generate(), UUIDv7.generate()]
      block_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(DocumentsMock, :contentions, fn ^document ->
        [%{reason: :compete, proposal_ids: ids, scope: :block, block_id: block_id}]
      end)

      assert {:ok, %{contentions: [contention]}} =
               call(@server, "doc_contentions", %{"document_id" => document.id})

      assert contention["proposal_ids"] == ids
      assert contention["reason"] == "compete"
      assert contention["block_id"] == block_id
    end
  end

  describe "annotations" do
    test "doc_annotations lists the notes still open on a block" do
      document = insert(:document)
      annotation = insert(:annotation, document: document)
      block_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(AnnotationsMock, :list_annotations, fn ^document, filter ->
        assert filter == %{block_id: block_id, confirmed: false}
        [annotation]
      end)

      assert {:ok, %{annotations: [row]}} =
               call(@server, "doc_annotations", %{
                 "document_id" => document.id,
                 "block_id" => block_id,
                 "confirmed" => false
               })

      assert row["id"] == annotation.id
      assert row["content"] == annotation.content
    end

    test "doc_annotation reads one thread in full" do
      document = insert(:document)
      annotation = %{insert(:annotation, document: document) | replies: []}

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(AnnotationsMock, :get_annotation!, fn ^document, id ->
        assert id == annotation.id
        annotation
      end)

      assert {:ok, shown} =
               call(@server, "doc_annotation", %{
                 "document_id" => document.id,
                 "annotation_id" => annotation.id
               })

      assert shown["id"] == annotation.id
      assert shown["replies"] == []
    end

    test "doc_annotate says where the note landed", %{current_actor: actor} do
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
               call(@server, "doc_annotate", %{
                 "document_id" => document.id,
                 "body" => "This is wrong."
               })

      assert message == "#{annotation.id}  about the document as a whole"
    end

    test "doc_annotate reports a block that is no longer there" do
      document = insert(:document)
      annotation = %{insert(:annotation, document: document) | block_id: nil}
      block_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)
      expect(AnnotationsMock, :create_annotation, fn ^document, _attrs -> {:ok, annotation} end)

      assert {:ok, message} =
               call(@server, "doc_annotate", %{
                 "document_id" => document.id,
                 "body" => "This is wrong.",
                 "block_id" => block_id
               })

      assert message =~ "unanchored -- the block you named is not in this document"
    end

    test "doc_annotation_reply writes one reply and says which note carries it" do
      document = insert(:document)
      annotation = insert(:annotation, document: document)
      reply = insert(:annotation_reply, annotation: annotation)
      conversation_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(AnnotationsMock, :get_annotation!, fn ^document, _id -> annotation end)

      expect(AnnotationsMock, :create_reply, fn ^annotation, attrs ->
        assert attrs["content"] == "Fixed."
        assert attrs["conversation_id"] == conversation_id
        {:ok, reply}
      end)

      assert {:ok, message} =
               call(
                 @server,
                 "doc_annotation_reply",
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

  describe "doc_backlinks" do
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

      assert {:ok, answer} = call(@server, "doc_backlinks", %{"document_id" => id})
      assert answer["total"] == 1
      assert [%{"source_type" => "task", "count" => 1, "entries" => [entry]}] = answer["groups"]
      assert entry["label"] == "rollout plan"
    end
  end
end
