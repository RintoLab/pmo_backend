defmodule RintoPMO.LegacyDraftFixture do
  @moduledoc false

  import Ecto.Query
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Repo
  alias RintoPMO.Reviews.{DocumentRevision, Review, ReviewDocument}

  # Simulate a row that predates the cutover. Only the single fixture insert
  # is exempt from the new-row trigger, on the disposable test DB connection.
  def create(book_id, attrs) do
    attrs = Web.normalize_fields(attrs, [:markdown])

    Repo.transact(fn repo ->
      book = repo.one!(from b in Review, where: b.id == ^book_id, lock: "FOR UPDATE")

      if book.archived_at, do: {:error, :review_archived}, else: seed(repo, book, attrs)
    end)
    |> Guard.unwrap_error()
  end

  defp seed(repo, book, attrs) do
    change = ReviewDocument.changeset(%ReviewDocument{review_id: book.id}, attrs)

    with {:ok, item} <- insert_pre_cutover(repo, change),
         :ok <- Guard.bind_and_check(repo, [], Guard.prose(attrs, [:markdown])) do
      repo.insert!(%DocumentRevision{
        document_id: item.id,
        title: item.title,
        markdown: item.markdown,
        version: item.version
      })

      book |> Ecto.Changeset.change(updated_at: DateTime.utc_now()) |> repo.update!()
      {:ok, item}
    end
  end

  defp insert_pre_cutover(repo, change) do
    repo.query!("SET LOCAL session_replication_role = replica")

    try do
      repo.insert(change, mode: :savepoint)
    after
      repo.query!("SET LOCAL session_replication_role = origin")
    end
  end
end
