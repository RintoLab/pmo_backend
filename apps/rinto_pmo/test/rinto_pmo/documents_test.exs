defmodule RintoPMO.DocumentsTest do
  use RintoPMO.DataCase, async: true
  use Oban.Testing, repo: RintoPMO.Repo

  alias RintoPMO.Actors
  alias RintoPMO.ActorsMock
  alias RintoPMO.Documents
  alias RintoPMO.Documents.{ContentBlocks, Document, DocumentRevision, Revisions}

  setup do
    stub_with(ActorsMock, Actors)
    :ok
  end

  test "creates and reads independent documents without a default" do
    actor = insert(:multica_agent)

    for attrs <- [
          %{title: "A note", actor_id: actor.id},
          %{"title" => "A note", "actor_id" => actor.id}
        ] do
      assert {:ok, document} = Documents.create_document(attrs)
      rev = Documents.get_document!(document.id).latest_revision
      assert {"A note", ""} = ContentBlocks.title_and_markdown(rev.blocks)
      assert document.requirement_id == nil
      assert document.content_format == :blocks_v2
    end
  end

  describe "who a new document is by" do
    test "credits the named actor on the initial blocks" do
      actor = insert(:actor)

      assert {:ok, document} =
               Documents.create_document(%{
                 title: "Written by a person",
                 actor_id: actor.id,
                 markdown: "## One\n\nText"
               })

      blocks = Documents.get_document!(document.id).latest_revision.blocks
      assert Enum.map(blocks, & &1.actor_id) == [actor.id, actor.id]
      assert Enum.map(blocks, & &1.role) == [:title, :body]
    end
  end

  describe "documents" do
    test "creates a document with an initial revision, cutting the body into blocks" do
      actor = insert(:actor, enabled: false)

      assert {:ok, %Document{} = document} =
               create_document(%{
                 title: "Plan",
                 actor_id: actor.id,
                 markdown: "## Background\n\nContext\n\n## Goals\n\nGoals"
               })

      assert %DocumentRevision{parent_id: nil, title: nil} = revision = document.latest_revision

      assert {"Plan", "## Background\n\nContext\n\n## Goals\n\nGoals"} =
               ContentBlocks.title_and_markdown(revision.blocks)

      body_blocks = Enum.filter(revision.blocks, &(&1.role == :body))

      assert Enum.map(body_blocks, & &1.content) == [
               "## Background\n\nContext\n\n",
               "## Goals\n\nGoals"
             ]

      assert Enum.map(revision.blocks, & &1.position) == [0, 1, 2]
      assert Enum.map(revision.blocks, & &1.actor_id) == [actor.id, actor.id, actor.id]
      assert Enum.uniq(Enum.map(revision.blocks, & &1.block_id)) |> length() == 3
    end

    test "allows a document without a body" do
      actor = insert(:multica_agent)

      assert {:ok, document} =
               Documents.create_document(%{title: "Empty draft", actor_id: actor.id})

      assert [%{role: :title, content: "Empty draft"}] = document.latest_revision.blocks
    end

    test "preserves a whitespace-only body verbatim under blocks_v2" do
      assert {:ok, document} =
               Documents.create_document(%{
                 title: "Empty draft",
                 actor_id: insert(:actor).id,
                 markdown: "\n\n   \n"
               })

      assert {"Empty draft", "\n\n   \n"} =
               ContentBlocks.title_and_markdown(document.latest_revision.blocks)
    end

    test "requires an actor on creation" do
      assert {:error, :validation_error, %{actor_id: ["can't be blank"]}} =
               Documents.create_document(%{title: "Plan", markdown: "## One\n\ntext"})
    end

    test "rejects a body that is not a string" do
      actor = insert(:multica_agent)

      assert {:error, :validation_error, %{markdown: _}} =
               Documents.create_document(%{
                 title: "Plan",
                 actor_id: actor.id,
                 markdown: %{"nope" => true}
               })
    end

    test "requires the revision title" do
      actor = insert(:multica_agent)

      assert {:error, :validation_error, %{title: ["can't be blank"]}} =
               Documents.create_document(%{actor_id: actor.id})
    end

    test "rejects a blank revision title" do
      actor = insert(:multica_agent)

      assert {:error, :validation_error, %{title: ["can't be blank"]}} =
               Documents.create_document(%{title: "", actor_id: actor.id})
    end

    test "lists independent documents and hides archives" do
      {:ok, first} = create_document(%{title: "First"})
      {:ok, second} = create_document(%{title: "Second"})
      {:ok, archived} = create_document(%{title: "Archived"})
      {:ok, _} = Documents.archive_document(archived)

      assert document_ids(Documents.list_documents(%{})) == MapSet.new([first.id, second.id])
    end

    test "fetches a top-level document by id" do
      {:ok, document} = create_document(%{title: "Top-level resource"})

      assert Documents.get_document!(document.id).id == document.id
    end

    test "archives a document idempotently" do
      {:ok, document} = create_document(%{title: "Draft"})

      assert {:ok, archived} = Documents.archive_document(document)
      assert %DateTime{} = archived.archived_at
      assert {:ok, archived_again} = Documents.archive_document(archived)
      assert archived_again.archived_at == archived.archived_at
      assert Documents.list_documents(%{}) == []
    end
  end

  describe "document status" do
    test "every requirement document is created draft" do
      req = insert(:requirement)
      actor = insert(:multica_agent)

      assert {:ok, document} =
               Documents.create_document(%{
                 title: "Written down",
                 actor_id: actor.id,
                 requirement_id: req.id
               })

      assert document.status == :draft
      assert Documents.get_document!(document.id).status == :draft
    end

    test "ignores a caller trying to create a requirement document already adopted" do
      req = insert(:requirement)
      actor = insert(:multica_agent)

      assert {:ok, document} =
               Documents.create_document(%{
                 title: "Claims to count",
                 actor_id: actor.id,
                 requirement_id: req.id,
                 status: :formal
               })

      assert document.status == :draft
      assert Documents.get_document!(document.id).status == :draft
    end

    test "lists both kinds together, or either one alone" do
      req = insert(:requirement)
      {:ok, scratch} = create_req_document(req, %{title: "Scratch"})
      {:ok, adopted} = create_req_document(req, %{title: "Adopted"})
      {:ok, adopted} = Documents.formalize_document(adopted)

      assert document_ids(Documents.list_documents(%{requirement_id: req.id})) ==
               MapSet.new([scratch.id, adopted.id])

      assert document_ids(Documents.list_documents(%{requirement_id: req.id, status: :draft})) ==
               MapSet.new([scratch.id])

      assert document_ids(Documents.list_documents(%{requirement_id: req.id, status: :formal})) ==
               MapSet.new([adopted.id])
    end

    test "formalizes a draft document idempotently, touching nothing else" do
      req = insert(:requirement)
      {:ok, document} = create_req_document(req, %{title: "Scratch"})

      assert {:ok, formal} = Documents.formalize_document(document)
      assert formal.status == :formal
      assert formal.id == document.id

      assert {:ok, formal_again} = Documents.formalize_document(formal)
      assert formal_again.status == :formal

      revisions = Documents.list_revisions(document)
      assert length(revisions) == 1

      assert {"Scratch", ""} =
               ContentBlocks.title_and_markdown(
                 Documents.get_document!(document.id).latest_revision.blocks
               )
    end

    test "refuses to walk an applied document back to formal" do
      req = insert(:requirement)
      {:ok, document} = create_req_document(req, %{title: "Consumed"})
      {:ok, document} = Documents.formalize_document(document)

      applied = %{document | status: :applied}

      assert {:error, changeset} = Documents.formalize_document(applied)
      assert "an applied document cannot go back to formal" in errors_on(changeset).status
    end

    test "an adopted document rejects direct revision writes" do
      req = insert(:requirement)
      actor = insert(:actor)

      {:ok, document} =
        create_req_document(req, %{
          title: "Adopted",
          actor_id: actor.id,
          markdown: "## One\n\nText"
        })

      {:ok, document} = Documents.formalize_document(document)

      document = Documents.get_document!(document.id)
      [_title, block] = document.latest_revision.blocks

      assert {:error, :document_read_only, %{}} =
               Documents.create_revision(document, %{
                 base_revision_id: document.latest_revision.id,
                 block_ops: [
                   %{
                     op: :update,
                     block_id: block.block_id,
                     actor_id: actor.id,
                     content: "Rewritten"
                   }
                 ]
               })

      assert Documents.get_document!(document.id).status == :formal
    end
  end

  describe "pinning a document" do
    test "every document is created unpinned" do
      actor = insert(:multica_agent)

      assert {:ok, document} =
               Documents.create_document(%{title: "Written down", actor_id: actor.id})

      refute document.pin
      refute Documents.get_document!(document.id).pin
    end

    test "ignores a caller trying to create a document already pinned" do
      actor = insert(:multica_agent)

      assert {:ok, document} =
               Documents.create_document(%{
                 title: "Claims to sit at the front",
                 actor_id: actor.id,
                 pin: true
               })

      refute document.pin
      refute Documents.get_document!(document.id).pin
    end

    test "pins and unpins idempotently, touching nothing else" do
      req = insert(:requirement)
      {:ok, document} = create_req_document(req, %{title: "Scratch"})

      assert {:ok, pinned} = Documents.pin_document(document)
      assert pinned.pin
      assert pinned.id == document.id
      assert pinned.status == :draft

      assert {:ok, pinned_again} = Documents.pin_document(pinned)
      assert pinned_again.pin

      assert {:ok, unpinned} = Documents.unpin_document(pinned_again)
      refute unpinned.pin

      assert {:ok, unpinned_again} = Documents.unpin_document(unpinned)
      refute unpinned_again.pin
    end

    test "lists pinned documents ahead of newer unpinned ones" do
      {:ok, older_pinned} = create_document(%{title: "Older pinned"})
      {:ok, newer_unpinned} = create_document(%{title: "Newer unpinned"})
      {:ok, _} = Documents.pin_document(older_pinned)

      assert Enum.map(Documents.list_documents(%{}), & &1.id) == [
               older_pinned.id,
               newer_unpinned.id
             ]
    end
  end

  describe "revisions" do
    test "applies block operations into a new immutable snapshot" do
      req = insert(:requirement)
      first_actor = insert(:actor)
      second_actor = insert(:actor)

      {:ok, document} =
        create_req_document(req, %{
          title: "Plan",
          actor_id: first_actor.id,
          markdown: "## First\n\nOld\n\n## Second\n\nKeep"
        })

      parent = document.latest_revision
      [_title, first, second] = parent.blocks

      assert {:ok, revision} =
               Documents.create_revision(document, %{
                 base_revision_id: parent.id,
                 change_summary: "Revise the first section",
                 block_ops: [
                   %{
                     op: :update,
                     block_id: first.block_id,
                     actor_id: second_actor.id,
                     content: "## First\n\nNew"
                   },
                   %{op: :move_after, block_id: second.block_id, after_block_id: nil}
                 ]
               })

      assert revision.parent_id == parent.id
      assert revision.id > parent.id
      [title_block, moved, updated] = revision.blocks
      assert title_block.role == :title and title_block.content == "Plan"
      assert [moved.block_id, updated.block_id] == [second.block_id, first.block_id]
      assert moved.actor_id == first_actor.id
      assert updated.actor_id == second_actor.id
      assert updated.content == "## First\n\nNew"

      persisted_parent = Documents.get_revision!(document, parent.id)
      parent_body = Enum.filter(persisted_parent.blocks, &(&1.role == :body))

      assert Enum.map(parent_body, & &1.content) == [
               "## First\n\nOld\n\n",
               "## Second\n\nKeep"
             ]
    end

    test "creates a revision even when the frontend submits no content change" do
      req = insert(:requirement)
      {:ok, document} = create_req_document(req, %{title: "Draft"})
      parent = document.latest_revision

      assert {:ok, revision} =
               Documents.create_revision(document, %{base_revision_id: parent.id})

      assert revision.parent_id == parent.id
      assert [%{role: :title, content: "Draft"}] = revision.blocks
    end

    test "a new revision takes the latest flag off its parent" do
      req = insert(:requirement)
      {:ok, document} = create_req_document(req, %{title: "Draft"})
      first = document.latest_revision

      assert Repo.get!(DocumentRevision, first.id).is_latest

      {:ok, second} = Documents.create_revision(document, %{base_revision_id: first.id})

      refute Repo.get!(DocumentRevision, first.id).is_latest
      assert Repo.get!(DocumentRevision, second.id).is_latest

      assert [second.id] ==
               Revisions.latest()
               |> where([revision], revision.document_id == ^document.id)
               |> select([revision], revision.id)
               |> Repo.all()
    end

    test "rejects a stale base revision" do
      req = insert(:requirement)
      {:ok, document} = create_req_document(req, %{title: "Draft"})
      first = document.latest_revision
      {:ok, second} = Documents.create_revision(document, %{base_revision_id: first.id})

      assert {:error, :stale_document, %{current_revision_id: current_id}} =
               Documents.create_revision(document, %{base_revision_id: first.id})

      assert current_id == second.id
    end

    test "returns invalid block operation details" do
      req = insert(:requirement)
      {:ok, document} = create_req_document(req, %{title: "Draft"})
      parent = document.latest_revision
      missing_block_id = UUIDv7.generate()

      assert {:error, :invalid_block_op,
              %{operation_index: 0, reason: "block_id does not identify a current block"}} =
               Documents.create_revision(document, %{
                 base_revision_id: parent.id,
                 block_ops: [%{op: :delete, block_id: missing_block_id}]
               })
    end

    test "lists revisions by descending UUIDv7 id and fetches scoped snapshots" do
      req = insert(:requirement)
      {:ok, document} = create_req_document(req, %{title: "Draft"})
      first = document.latest_revision
      {:ok, second} = Documents.create_revision(document, %{base_revision_id: first.id})

      assert Enum.map(Documents.list_revisions(document), & &1.id) == [second.id, first.id]
      assert Documents.get_revision!(document, first.id).id == first.id

      other_document = insert(:document)
      other_revision = insert(:document_revision, document: other_document)

      assert_raise Ecto.NoResultsError, fn ->
        Documents.get_revision!(document, other_revision.id)
      end
    end
  end

  defp create_document(attrs) do
    attrs = Map.put_new_lazy(attrs, :actor_id, fn -> insert(:multica_agent).id end)
    Documents.create_document(attrs)
  end

  defp create_req_document(req, attrs) do
    attrs
    |> Map.put(:requirement_id, req.id)
    |> Map.put_new(:kind, :general)
    |> create_document()
  end

  defp document_ids(documents) do
    documents |> Enum.map(& &1.id) |> MapSet.new()
  end
end
