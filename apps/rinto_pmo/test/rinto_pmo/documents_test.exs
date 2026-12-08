defmodule RintoPMO.DocumentsTest do
  use RintoPMO.DataCase, async: true
  use Oban.Testing, repo: RintoPMO.Repo

  alias RintoPMO.Actors
  alias RintoPMO.ActorsMock
  alias RintoPMO.Documents
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.DocumentRevision
  alias RintoPMO.Documents.Revisions

  setup do
    # Creating a document inside a topic reads that topic to learn who wrote it,
    # and a plain chat sends it on to the default actor.
    stub_with(ActorsMock, Actors)
    :ok
  end

  test "creates and reads independent documents without a default" do
    for attrs <- [%{title: "A note"}, %{"title" => "A note"}] do
      assert {:ok, document} = Documents.create_document(attrs)
      assert Documents.get_document!(document.id).latest_revision.title == "A note"
      assert document.requirement_id == nil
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
      assert Enum.map(blocks, & &1.actor_id) == [actor.id]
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

      assert %DocumentRevision{parent_id: nil, title: "Plan"} =
               revision =
               document.latest_revision

      assert Enum.map(revision.blocks, & &1.content) == [
               "## Background\n\nContext",
               "## Goals\n\nGoals"
             ]

      assert Enum.map(revision.blocks, & &1.position) == [0, 1]
      assert Enum.map(revision.blocks, & &1.actor_id) == [actor.id, actor.id]
      assert Enum.uniq(Enum.map(revision.blocks, & &1.block_id)) |> length() == 2
    end

    test "allows a document without a body" do
      assert {:ok, document} = Documents.create_document(%{title: "Empty draft"})
      assert %{blocks: []} = document.latest_revision
    end

    test "a body with nothing but whitespace produces no blocks" do
      assert {:ok, document} =
               Documents.create_document(%{
                 title: "Empty draft",
                 actor_id: insert(:actor).id,
                 markdown: "\n\n   \n"
               })

      assert %{blocks: []} = document.latest_revision
    end

    test "requires an actor for a body that produces blocks" do
      assert {:error, changeset} =
               Documents.create_document(%{title: "Plan", markdown: "## One\n\ntext"})

      assert %{revisions: [%{blocks: [%{actor_id: ["can't be blank"]}]}]} = errors_on(changeset)
    end

    test "rejects a body that is not a string" do
      assert {:error, changeset} =
               Documents.create_document(%{title: "Plan", markdown: %{"nope" => true}})

      assert %{markdown: ["is invalid"]} = errors_on(changeset)
    end

    test "requires the revision title" do
      assert {:error, changeset} = Documents.create_document(%{})
      assert %{revisions: [%{title: ["can't be blank"]}]} = errors_on(changeset)
    end

    test "rejects a blank revision title" do
      assert {:error, changeset} = Documents.create_document(%{title: ""})
      assert %{revisions: [%{title: title_errors}]} = errors_on(changeset)

      assert "can't be blank" in title_errors or
               Enum.any?(title_errors, &String.contains?(&1, "at least"))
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

  # Writing something down is not vouching for it, so a document is `:draft`
  # until a person says otherwise. That makes draft the common case, which is
  # the whole reason such documents have to stay visible: filtering them out by
  # default would hide nearly the entire corpus.
  describe "document status" do
    test "every document is created draft" do
      assert {:ok, document} = Documents.create_document(%{title: "Written down"})
      assert document.status == :draft
      assert Documents.get_document!(document.id).status == :draft
    end

    # The same rule as block attribution: a caller that could declare its own
    # work adopted would be declaring that the review never needed to happen.
    test "ignores a caller trying to create a document already adopted" do
      assert {:ok, document} =
               Documents.create_document(%{title: "Claims to count", status: :formal})

      assert document.status == :draft
      assert Documents.get_document!(document.id).status == :draft
    end

    test "lists both kinds together, or either one alone" do
      {:ok, scratch} = create_document(%{title: "Scratch"})
      {:ok, adopted} = create_document(%{title: "Adopted"})
      {:ok, adopted} = Documents.formalize_document(adopted)

      assert document_ids(Documents.list_documents(%{})) ==
               MapSet.new([scratch.id, adopted.id])

      assert document_ids(Documents.list_documents(%{status: :draft})) ==
               MapSet.new([scratch.id])

      assert document_ids(Documents.list_documents(%{status: :formal})) ==
               MapSet.new([adopted.id])

      assert document_ids(Documents.list_documents(%{status: :formal})) ==
               MapSet.new([adopted.id])
    end

    test "formalizes a draft document idempotently, touching nothing else" do
      {:ok, document} = create_document(%{title: "Scratch"})

      assert {:ok, formal} = Documents.formalize_document(document)
      assert formal.status == :formal
      assert formal.id == document.id

      assert {:ok, formal_again} = Documents.formalize_document(formal)
      assert formal_again.status == :formal

      revisions = Documents.list_revisions(document)
      assert length(revisions) == 1
      assert Documents.get_document!(document.id).latest_revision.title == "Scratch"
    end

    # Idempotent is not the same as permissive. An applied document has already
    # been consumed downstream, and reporting success would tell the caller it
    # is available to be consumed again.
    test "refuses to walk an applied document back to formal" do
      {:ok, document} = create_document(%{title: "Consumed"})
      {:ok, document} = Documents.formalize_document(document)

      applied = %{document | status: :applied}

      assert {:error, changeset} = Documents.formalize_document(applied)
      assert "an applied document cannot go back to formal" in errors_on(changeset).status
    end

    test "an adopted document rejects direct revision writes" do
      actor = insert(:actor)

      {:ok, document} =
        create_document(%{
          title: "Adopted",
          actor_id: actor.id,
          markdown: "## One\n\nText"
        })

      {:ok, document} = Documents.formalize_document(document)

      document = Documents.get_document!(document.id)
      [block] = document.latest_revision.blocks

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

  # A bookmark, not a status. Pinning does not adopt the document, and a
  # caller that tries to create one already pinned is not heard -- the same
  # rule status follows, for the same reason: the choice is a person's later.
  describe "pinning a document" do
    test "every document is created unpinned" do
      assert {:ok, document} = Documents.create_document(%{title: "Written down"})
      refute document.pin
      refute Documents.get_document!(document.id).pin
    end

    test "ignores a caller trying to create a document already pinned" do
      assert {:ok, document} =
               Documents.create_document(%{title: "Claims to sit at the front", pin: true})

      refute document.pin
      refute Documents.get_document!(document.id).pin
    end

    test "pins and unpins idempotently, touching nothing else" do
      {:ok, document} = create_document(%{title: "Scratch"})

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

      revisions = Documents.list_revisions(document)
      assert length(revisions) == 1
      assert Documents.get_document!(document.id).latest_revision.title == "Scratch"
    end

    test "lists pinned documents ahead of newer unpinned ones" do
      {:ok, older} = create_document(%{title: "Older"})
      {:ok, newer} = create_document(%{title: "Newer"})
      {:ok, _older} = Documents.pin_document(older)

      assert Enum.map(Documents.list_documents(%{}), & &1.id) ==
               [older.id, newer.id]
    end
  end

  describe "revisions" do
    test "applies block operations into a new immutable snapshot" do
      first_actor = insert(:actor)

      second_actor = insert(:actor, kind: :ai)

      {:ok, document} =
        create_document(%{
          title: "Plan",
          actor_id: first_actor.id,
          markdown: "## First\n\nOld\n\n## Second\n\nKeep"
        })

      parent = document.latest_revision
      [first, second] = parent.blocks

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
      assert revision.title == parent.title
      assert revision.id > parent.id
      assert Enum.map(revision.blocks, & &1.block_id) == [second.block_id, first.block_id]

      [moved, updated] = revision.blocks
      assert moved.actor_id == first_actor.id
      assert updated.actor_id == second_actor.id
      assert updated.content == "## First\n\nNew"

      persisted_parent = Documents.get_revision!(document, parent.id)

      assert Enum.map(persisted_parent.blocks, & &1.content) == [
               "## First\n\nOld",
               "## Second\n\nKeep"
             ]
    end

    test "creates a revision even when the frontend submits no content change" do
      {:ok, document} = create_document(%{title: "Draft"})
      parent = document.latest_revision

      assert {:ok, revision} =
               Documents.create_revision(document, %{base_revision_id: parent.id})

      assert revision.parent_id == parent.id
      assert revision.title == parent.title
      assert revision.blocks == []
    end

    # Every read of a document and every read of a block goes through this
    # flag, so a revision that landed without demoting its parent would not be
    # a stale row -- it would be two current ones, and nothing downstream has
    # a tiebreak.
    test "a new revision takes the latest flag off its parent" do
      {:ok, document} = create_document(%{title: "Draft"})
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
      {:ok, document} = create_document(%{title: "Draft"})
      first = document.latest_revision
      {:ok, second} = Documents.create_revision(document, %{base_revision_id: first.id})

      assert {:error, :stale_document, %{current_revision_id: current_id}} =
               Documents.create_revision(document, %{base_revision_id: first.id})

      assert current_id == second.id
    end

    test "returns invalid block operation details" do
      {:ok, document} = create_document(%{title: "Draft"})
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
      {:ok, document} = create_document(%{title: "Draft"})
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

  # Breaking a plan down produces a second document, and an ordinary one: it
  # starts `:draft` like everything else and has to be adopted in its own right
  # before anything downstream may act on it. The gate sits on the *source* --
  # only a plan somebody vouched for is worth turning into work.
  defp create_document(attrs) do
    Documents.create_document(attrs)
  end

  defp document_ids(documents) do
    documents |> Enum.map(& &1.id) |> MapSet.new()
  end
end
