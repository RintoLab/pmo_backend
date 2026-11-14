defmodule RintoPMO.ReviewsTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Reviews
  alias RintoPMO.Reviews.DocumentRevision
  alias RintoPMO.Reviews.ReviewDocument

  setup do
    project = insert(:project)
    {:ok, review} = Reviews.create_review(project, %{title: "  Cross-session review  "})
    %{project: project, review: review}
  end

  test "notes save immediately, preserve arbitrary Markdown and create no ordinary documents or work",
       %{review: review} do
    counts = Enum.map(["documents", "conversations", "oban_jobs"], &Repo.aggregate(&1, :count))
    text = "# Findings\n\n[Unresolved reference](rinto://document/#{UUIDv7.generate()})\n\n  "
    {:ok, document} = Reviews.create_document(review.id, %{title: " Roadmap ", markdown: text})
    assert document.title == "Roadmap"
    assert document.markdown == text
    assert document.version == 1
    assert Reviews.get_review!(review.id).title == "Cross-session review"
    assert Reviews.get_review!(review.id).document_count == 1

    assert Enum.map(["documents", "conversations", "oban_jobs"], &Repo.aggregate(&1, :count)) ==
             counts

    [revision] = Reviews.list_revisions(review.id, document.id)
    assert Reviews.get_revision!(review.id, document.id, revision.id).markdown == text
  end

  test "stale sessions cannot overwrite a saved version, and restoring history creates a new version",
       %{review: review} do
    {:ok, document} = Reviews.create_document(review.id, %{title: "Notes", markdown: "first"})
    [original] = Reviews.list_revisions(review.id, document.id)

    {:ok, saved} =
      Reviews.update_document(review.id, document.id, %{base_version: 1, markdown: "second"})

    assert saved.version == 2

    assert {:error, :stale_review_document} =
             Reviews.update_document(review.id, document.id, %{
               base_version: 1,
               markdown: "lost update"
             })

    assert Reviews.get_document!(review.id, document.id).markdown == "second"
    assert Repo.aggregate(DocumentRevision, :count) == 2

    old = Reviews.get_revision!(review.id, document.id, original.id)

    {:ok, restored} =
      Reviews.update_document(review.id, document.id, %{
        base_version: 2,
        title: old.title,
        markdown: old.markdown
      })

    assert restored.version == 3
    assert restored.markdown == "first"
    assert Enum.map(Reviews.list_revisions(review.id, document.id), & &1.version) == [3, 2, 1]
  end

  test "partial saves preserve content, empty clears it, and no-op saves do not add history", %{
    review: review
  } do
    {:ok, document} = Reviews.create_document(review.id, %{title: "Notes", markdown: "body"})

    {:ok, renamed} =
      Reviews.update_document(review.id, document.id, %{base_version: 1, title: "Renamed"})

    assert renamed.markdown == "body"

    {:ok, same} =
      Reviews.update_document(review.id, document.id, %{
        base_version: 2,
        title: "Renamed",
        markdown: "body"
      })

    assert same.version == 2

    {:ok, empty} =
      Reviews.update_document(review.id, document.id, %{base_version: 2, markdown: ""})

    assert empty.markdown == ""
    assert empty.version == 3
  end

  test "invalid content and missing versions are refused without partial writes", %{
    review: review
  } do
    for attrs <- [%{title: nil}, %{title: "  "}, %{title: "Notes", markdown: nil}] do
      assert {:error, %Ecto.Changeset{}} = Reviews.create_document(review.id, attrs)
    end

    assert Repo.aggregate(ReviewDocument, :count) == 0
    assert Repo.aggregate(DocumentRevision, :count) == 0
    {:ok, document} = Reviews.create_document(review.id, %{title: "Notes"})

    for attrs <- [
          %{markdown: "no version"},
          %{base_version: 0},
          %{base_version: 1, markdown: nil},
          %{base_version: 1, title: nil}
        ] do
      assert {:error, %Ecto.Changeset{}} = Reviews.update_document(review.id, document.id, attrs)
    end

    assert Reviews.get_document!(review.id, document.id).version == 1
    assert Repo.aggregate(DocumentRevision, :count) == 1
    assert {:error, %Ecto.Changeset{}} = Reviews.update_review(review.id, %{description: nil})
  end

  test "ownership is exclusive and immutable, including historical snapshots", %{
    project: project,
    review: review
  } do
    {:ok, other} = Reviews.create_review(project, %{title: "Other"})
    {:ok, document} = Reviews.create_document(review.id, %{title: "Notes", review_id: other.id})
    assert document.review_id == review.id

    {:ok, updated} =
      Reviews.update_document(review.id, document.id, %{base_version: 1, review_id: other.id})

    assert updated.review_id == review.id
    assert_raise Ecto.NoResultsError, fn -> Reviews.get_document!(other.id, document.id) end

    assert_raise Ecto.NoResultsError, fn ->
      Reviews.update_document(other.id, document.id, %{base_version: 1, markdown: "wrong scope"})
    end

    [revision] = Reviews.list_revisions(review.id, document.id)

    assert_raise Ecto.NoResultsError, fn ->
      Reviews.get_revision!(other.id, document.id, revision.id)
    end

    {:ok, other_doc} = Reviews.create_document(review.id, %{title: "Second"})

    assert_raise Ecto.NoResultsError, fn ->
      Reviews.get_revision!(review.id, other_doc.id, revision.id)
    end
  end

  test "archive retains reads and history, blocks writes, and can be restored", %{review: review} do
    {:ok, document} = Reviews.create_document(review.id, %{title: "Notes"})
    {:ok, archived} = Reviews.set_archived(review.id, true)
    assert archived.archived_at
    assert Reviews.list_reviews() == []
    assert [%{id: id}] = Reviews.list_reviews(%{archived: true})
    assert id == review.id
    assert Reviews.get_document!(review.id, document.id)
    assert length(Reviews.list_revisions(review.id, document.id)) == 1
    assert {:error, :review_archived} = Reviews.create_document(review.id, %{title: "New"})

    assert {:error, :review_archived} =
             Reviews.update_document(review.id, document.id, %{base_version: 1, markdown: "new"})

    assert {:error, :review_archived} = Reviews.update_review(review.id, %{title: "New"})
    assert {:ok, %{archived_at: nil}} = Reviews.set_archived(review.id, false)

    assert {:ok, %{version: 2}} =
             Reviews.update_document(review.id, document.id, %{base_version: 1, markdown: "new"})
  end

  test "project and literal text filters isolate results; directory reads omit bodies", %{
    project: project,
    review: review
  } do
    {:ok, _other} = Reviews.create_review(insert(:project), %{title: "Elsewhere"})

    {:ok, document} =
      Reviews.create_document(review.id, %{title: "Notes", markdown: "Progress: 50%_done"})

    {:ok, _another} = Reviews.create_document(review.id, %{title: "Other", markdown: "50xxdone"})
    assert [%{id: id}] = Reviews.list_reviews(%{project_id: project.id, q: "SESSION"})
    assert id == review.id
    assert [%{id: found}] = Reviews.list_documents(review.id, "50%_")
    assert found == document.id
    assert Reviews.list_documents(review.id, "missing") == []
  end
end
