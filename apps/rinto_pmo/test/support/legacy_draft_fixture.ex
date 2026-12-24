defmodule RintoPMO.LegacyDraftFixture do
  @moduledoc false

  import Ecto.Query

  alias Ecto.Changeset
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Documents.{ContentRevision, Document}
  alias RintoPMO.References.{Guard, Web}
  alias RintoPMO.Repo
  alias RintoPMO.Reviews.{Content, DocumentRevision, Review, ReviewDocument}

  # Seed a DraftBook document directly in tests using the dedicated blocks_v2 storage contract.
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

    with {:ok, validated} <- Changeset.apply_action(change, :insert),
         :ok <- Guard.bind_and_check(repo, [], Guard.prose(attrs, [:markdown])),
         {:ok, source} <- Content.prepare(validated.title, validated.markdown),
         actor = ensure_actor(repo),
         {:ok, doc} <-
           repo.insert(%Document{
             is_native: false,
             content_format: :blocks_v2,
             status: nil,
             kind: nil
           }),
         {:ok, item} <-
           repo.insert(%ReviewDocument{
             review_id: book.id,
             document_id: doc.id,
             content_source: :dedicated,
             markdown: nil
           }),
         blocks = Content.blocks(source, nil, actor.id),
         {:ok, physical} <-
           ContentRevision.append_dedicated(repo, actor, {doc, nil}, blocks, :create),
         {:ok, business} <-
           repo.insert(%DocumentRevision{
             document_id: item.id,
             content_document_id: doc.id,
             document_revision_id: physical.id,
             version: item.version
           }),
         {:ok, _} <- repo.update(Changeset.change(book, updated_at: DateTime.utc_now())),
         {:ok, snapshot} <- Content.project(repo, item, business) do
      {:ok, Content.item_view(item, snapshot)}
    end
  end

  defp ensure_actor(repo) do
    case repo.one(from a in Actor, limit: 1) do
      %Actor{} = actor ->
        actor

      nil ->
        repo.insert!(RintoPMO.Factory.build(:multica_agent))
    end
  end
end
