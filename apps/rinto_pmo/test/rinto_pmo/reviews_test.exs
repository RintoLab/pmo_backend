defmodule RintoPMO.ReviewsTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Actors
  alias RintoPMO.Documents.Document
  alias RintoPMO.Reviews
  alias RintoPMO.Reviews.{DocumentRevision, DraftBook, ReviewDocument}

  setup do
    human = insert(:human_profile)
    caller = {:web, human.id, Actors.actor_token_generation()}
    {:ok, review} = Reviews.create_review(%{title: "  Cross-session review  "})
    %{review: review, caller: caller}
  end

  test "meta is JSONB context preserved by unrelated edits and archive operations", %{
    review: review
  } do
    assert review.meta == %{}

    meta = %{
      "repository" => "rinto/pmo",
      "branch" => "main",
      "context" => %{"refs" => ["task-1"]}
    }

    assert {:ok, %{meta: ^meta}} = Reviews.update_review(review.id, %{meta: meta})
    assert Reviews.get_review!(review.id).meta == meta
    assert [%{meta: ^meta}] = Reviews.list_reviews()

    assert %{rows: [["jsonb", ^meta]]} =
             Repo.query!("SELECT pg_typeof(meta)::text, meta FROM reviews WHERE id = $1", [
               Ecto.UUID.dump!(review.id)
             ])

    assert {:ok, %{meta: ^meta}} =
             Reviews.update_review(review.id, %{title: "Renamed", status: :completed})

    assert {:ok, %{meta: ^meta}} = Reviews.set_archived(review.id, true)
    assert {:error, :review_archived} = Reviews.update_review(review.id, %{meta: %{}})
    assert {:ok, %{meta: ^meta}} = Reviews.set_archived(review.id, false)

    replacement = %{"context" => %{"purpose" => "Follow-up"}}
    assert {:ok, %{meta: ^replacement}} = Reviews.update_review(review.id, %{meta: replacement})
    assert Reviews.get_review!(review.id).meta == replacement
    assert {:ok, %{meta: nil}} = Reviews.update_review(review.id, %{meta: nil})
    assert Reviews.get_review!(review.id).meta == nil
  end

  test "meta round-trips JSON objects, arrays and scalars" do
    for meta <- [
          %{"nested" => [true, false, nil, 4.5]},
          [],
          [1, "main"],
          "",
          "main",
          0,
          4.5,
          true,
          false,
          nil
        ] do
      assert {:ok, review} = Reviews.create_review(%{title: "JSON context", meta: meta})
      assert review.meta == meta
      assert Reviews.get_review!(review.id).meta == meta
    end
  end

  test "invalid JSONB values fail validation without changing meta", %{review: review} do
    for meta <- [
          {:not, :json},
          %{1 => "key"},
          %{"nested" => self()},
          [1 | 2],
          <<255>>,
          "nul\0",
          %{"nul\0" => true}
        ] do
      assert {:error, %Ecto.Changeset{errors: errors}} =
               Reviews.update_review(review.id, %{meta: meta})

      assert Keyword.has_key?(errors, :meta)
    end

    assert Reviews.get_review!(review.id).meta == %{}
  end

  test "independent reviews can complete and reopen without changing notes or archive state", %{
    review: review,
    caller: caller
  } do
    assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('projects')")
    assert review.status == :open

    {:ok, document} =
      RintoPMO.LegacyDraftFixture.create(review.id, %{title: "Notes", markdown: "Findings"})

    {:ok, completed} = Reviews.update_review(review.id, %{status: "completed"})
    assert completed.status == :completed
    assert is_nil(completed.archived_at)
    assert Reviews.list_reviews(%{status: :open}) == []
    assert [%{id: id}] = Reviews.list_reviews(%{status: :completed})
    assert id == review.id
    assert [%{id: ^id}] = Reviews.list_reviews()

    assert {:ok, %{version: 2}} =
             DraftBook.update(caller, review.id, document.id, %{
               base_version: 1,
               markdown: "Final"
             })

    assert Reviews.get_review!(review.id).status == :completed
    {:ok, _} = Reviews.set_archived(review.id, true)
    assert Reviews.list_reviews(%{status: :completed}) == []
    assert [%{status: :completed}] = Reviews.list_reviews(%{archived: true, status: :completed})
    assert Reviews.list_reviews(%{archived: true, status: :open}) == []
    assert {:error, :review_archived} = Reviews.update_review(review.id, %{status: :open})
    assert {:ok, %{status: :completed}} = Reviews.set_archived(review.id, false)
    assert {:ok, %{status: :open}} = Reviews.update_review(review.id, %{status: :open})
    assert {:ok, %{markdown: "Final"}} = DraftBook.read_document(caller, review.id, document.id)
    assert length(Reviews.list_revisions(review.id, document.id)) == 2
  end

  test "invalid completion states are refused without changing the review", %{review: review} do
    for status <- [nil, "", "pending", 1] do
      assert {:error, %Ecto.Changeset{}} =
               Reviews.create_review(%{title: "Invalid", status: status})

      assert {:error, %Ecto.Changeset{}} = Reviews.update_review(review.id, %{status: status})
    end

    assert Reviews.get_review!(review.id).status == :open
    assert length(Reviews.list_reviews()) == 1
  end

  test "notes save immediately, preserve arbitrary Markdown and create no ordinary documents or work",
       %{review: review, caller: caller} do
    native_count = Repo.aggregate(from(d in Document, where: d.is_native), :count)
    jobs_count = Repo.aggregate("oban_jobs", :count)
    text = "# Findings\n\n[Unresolved reference](rinto://document/#{UUIDv7.generate()})\n\n  "

    {:ok, document} =
      RintoPMO.LegacyDraftFixture.create(review.id, %{title: " Roadmap ", markdown: text})

    assert document.title == "Roadmap"
    assert document.markdown == text
    assert document.version == 1
    assert Reviews.get_review!(review.id).title == "Cross-session review"
    assert Reviews.get_review!(review.id).document_count == 1

    assert Repo.aggregate(from(d in Document, where: d.is_native), :count) == native_count
    assert Repo.aggregate("oban_jobs", :count) == jobs_count + 1

    [revision] = Reviews.list_revisions(review.id, document.id)

    assert {:ok, %{markdown: ^text}} =
             DraftBook.read_revision(caller, review.id, document.id, revision.id)
  end

  test "stale sessions cannot overwrite a saved version, and restoring history creates a new version",
       %{review: review, caller: caller} do
    {:ok, document} =
      RintoPMO.LegacyDraftFixture.create(review.id, %{title: "Notes", markdown: "first"})

    [original] = Reviews.list_revisions(review.id, document.id)

    {:ok, saved} =
      DraftBook.update(caller, review.id, document.id, %{base_version: 1, markdown: "second"})

    assert saved.version == 2

    assert {:error, :stale_review_document} =
             DraftBook.update(caller, review.id, document.id, %{
               base_version: 1,
               markdown: "lost update"
             })

    assert {:ok, %{markdown: "second"}} = DraftBook.read_document(caller, review.id, document.id)
    assert Repo.aggregate(DocumentRevision, :count) == 2

    {:ok, old} = DraftBook.read_revision(caller, review.id, document.id, original.id)

    {:ok, restored} =
      DraftBook.update(caller, review.id, document.id, %{
        base_version: 2,
        title: old.title,
        markdown: old.markdown
      })

    assert restored.version == 3
    assert restored.markdown == "first"
    assert Enum.map(Reviews.list_revisions(review.id, document.id), & &1.version) == [3, 2, 1]
  end

  test "partial saves preserve content, empty clears it, and no-op saves do not add history", %{
    review: review,
    caller: caller
  } do
    {:ok, document} =
      RintoPMO.LegacyDraftFixture.create(review.id, %{title: "Notes", markdown: "body"})

    {:ok, renamed} =
      DraftBook.update(caller, review.id, document.id, %{base_version: 1, title: "Renamed"})

    assert renamed.markdown == "body"

    {:ok, same} =
      DraftBook.update(caller, review.id, document.id, %{
        base_version: 2,
        title: "Renamed",
        markdown: "body"
      })

    assert same.version == 2

    {:ok, empty} =
      DraftBook.update(caller, review.id, document.id, %{base_version: 2, markdown: ""})

    assert empty.markdown == ""
    assert empty.version == 3
  end

  test "invalid content and missing versions are refused without partial writes", %{
    review: review,
    caller: caller
  } do
    for attrs <- [%{title: nil}, %{title: "  "}, %{title: "Notes", markdown: nil}] do
      assert {:error, %Ecto.Changeset{}} = RintoPMO.LegacyDraftFixture.create(review.id, attrs)
    end

    assert Repo.aggregate(ReviewDocument, :count) == 0
    assert Repo.aggregate(DocumentRevision, :count) == 0
    {:ok, document} = RintoPMO.LegacyDraftFixture.create(review.id, %{title: "Notes"})

    for attrs <- [
          %{markdown: "no version"},
          %{base_version: 0},
          %{base_version: 1, markdown: nil},
          %{base_version: 1, title: nil}
        ] do
      assert {:error, %Ecto.Changeset{}} =
               DraftBook.update(caller, review.id, document.id, attrs)
    end

    assert Reviews.get_document!(review.id, document.id).version == 1
    assert Repo.aggregate(DocumentRevision, :count) == 1
    assert {:error, %Ecto.Changeset{}} = Reviews.update_review(review.id, %{description: nil})
  end

  test "ownership is exclusive and immutable, including historical snapshots", %{
    review: review,
    caller: caller
  } do
    {:ok, other} = Reviews.create_review(%{title: "Other"})

    {:ok, document} =
      RintoPMO.LegacyDraftFixture.create(review.id, %{title: "Notes", review_id: other.id})

    assert document.review_id == review.id

    {:ok, updated} =
      DraftBook.update(caller, review.id, document.id, %{base_version: 1, review_id: other.id})

    assert updated.review_id == review.id
    assert_raise Ecto.NoResultsError, fn -> Reviews.get_document!(other.id, document.id) end

    assert {:error, :not_found} =
             DraftBook.update(caller, other.id, document.id, %{
               base_version: 1,
               markdown: "wrong scope"
             })

    [revision] = Reviews.list_revisions(review.id, document.id)

    assert_raise Ecto.NoResultsError, fn ->
      Reviews.get_revision!(other.id, document.id, revision.id)
    end

    {:ok, other_doc} = RintoPMO.LegacyDraftFixture.create(review.id, %{title: "Second"})

    assert_raise Ecto.NoResultsError, fn ->
      Reviews.get_revision!(review.id, other_doc.id, revision.id)
    end
  end

  test "archive retains reads and history, blocks writes, and can be restored", %{
    review: review,
    caller: caller
  } do
    {:ok, document} = RintoPMO.LegacyDraftFixture.create(review.id, %{title: "Notes"})
    {:ok, archived} = Reviews.set_archived(review.id, true)
    assert archived.archived_at
    assert Reviews.list_reviews() == []
    assert [%{id: id}] = Reviews.list_reviews(%{archived: true})
    assert id == review.id
    assert Reviews.get_document!(review.id, document.id)
    assert length(Reviews.list_revisions(review.id, document.id)) == 1

    assert {:error, :review_archived} =
             RintoPMO.LegacyDraftFixture.create(review.id, %{title: "New"})

    assert {:error, :review_archived} =
             DraftBook.update(caller, review.id, document.id, %{base_version: 1, markdown: "new"})

    assert {:error, :review_archived} = Reviews.update_review(review.id, %{title: "New"})
    assert {:ok, %{archived_at: nil}} = Reviews.set_archived(review.id, false)

    assert {:ok, %{version: 2}} =
             DraftBook.update(caller, review.id, document.id, %{base_version: 1, markdown: "new"})
  end

  test "status and literal text filters isolate results; directory reads omit bodies", %{
    review: review
  } do
    {:ok, _other} = Reviews.create_review(%{title: "Elsewhere", status: :completed})

    {:ok, document} =
      RintoPMO.LegacyDraftFixture.create(review.id, %{
        title: "Notes",
        markdown: "Progress: 50%_done"
      })

    {:ok, _another} =
      RintoPMO.LegacyDraftFixture.create(review.id, %{title: "Other", markdown: "50xxdone"})

    assert [%{id: id}] = Reviews.list_reviews(%{status: :open, q: "SESSION"})
    assert id == review.id
    assert [%{id: found}] = Reviews.list_documents(review.id, "50%_")
    assert found == document.id
    assert Reviews.list_documents(review.id, "missing") == []
  end
end
