defmodule RintoPMO.Documents.Behaviour do
  @moduledoc false

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.DocumentRevision

  @callback update_document_metadata(Document.t(), map()) ::
              {:ok, Document.t()} | {:error, Ecto.Changeset.t()}

  @type filter :: %{
          optional(:requirement_id) => String.t(),
          optional(:kind) => atom(),
          optional(:status) => Document.status()
        }

  @type publication :: %{
          result: :published,
          revision: DocumentRevision.t(),
          current_revision_id: UUIDv7.t(),
          document_id: UUIDv7.t(),
          accepted: [UUIDv7.t()]
        }

  @callback list_documents(filter()) :: [Document.t()]
  @callback get_document!(UUIDv7.t()) :: Document.t()
  @callback create_document(map()) ::
              {:ok, Document.t()} | {:error, Ecto.Changeset.t()}
  @callback preview_blocks(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  @callback archive_document(Document.t()) ::
              {:ok, Document.t()} | {:error, Ecto.Changeset.t()}
  @callback formalize_document(Document.t()) ::
              {:ok, Document.t()} | {:error, Ecto.Changeset.t()}
  @callback pin_document(Document.t()) ::
              {:ok, Document.t()} | {:error, Ecto.Changeset.t()}
  @callback unpin_document(Document.t()) ::
              {:ok, Document.t()} | {:error, Ecto.Changeset.t()}

  @callback list_revisions(Document.t()) :: [DocumentRevision.t()]
  @callback get_revision!(Document.t(), UUIDv7.t()) :: DocumentRevision.t()
  @callback create_revision(Document.t(), map()) ::
              {:ok, DocumentRevision.t()}
              | {:error, Ecto.Changeset.t()}
              | {:error, atom(), map()}

  @callback describe(Document.t()) :: {:ok, map()}
  @callback read_content(Document.t(), Actor.t(), map()) :: {:ok, map()} | {:error, atom(), map()}
  @callback update_content(Document.t(), Actor.t(), map()) ::
              {:ok, map()} | {:error, Ecto.Changeset.t()} | {:error, atom(), map()}
  @callback update_scoped_content(Document.t(), Actor.t(), map()) ::
              {:ok, map()} | {:error, Ecto.Changeset.t()} | {:error, atom(), map()}

  @callback commit_scoped_legacy(Document.t(), map()) ::
              {:ok, publication()} | {:error, Ecto.Changeset.t()} | {:error, atom(), map()}
  @callback commit_scoped_legacy_many([{Document.t(), map()}]) ::
              {:ok, [publication()]} | {:error, Ecto.Changeset.t()} | {:error, atom(), map()}

  @callback commit_proposals(Document.t(), map()) ::
              {:ok, publication()}
              | {:error, Ecto.Changeset.t()}
              | {:error, atom(), map()}
  @callback commit_many([{Document.t(), map()}]) ::
              {:ok, [publication()]}
              | {:error, Ecto.Changeset.t()}
              | {:error, atom(), map()}
  @callback apply_document(Document.t()) ::
              {:ok, Document.t()} | {:error, Ecto.Changeset.t()}
end
