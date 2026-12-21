defmodule RintoPMO.Reviews.DocumentRevision do
  @moduledoc "An immutable snapshot of a directly saved review document."
  use RintoPMO, :schema

  schema "review_document_revisions" do
    field :title, :string
    field :markdown, :string
    field :version, :integer
    belongs_to :document, RintoPMO.Reviews.ReviewDocument
    belongs_to :content_document, RintoPMO.Documents.Document
    belongs_to :document_revision, RintoPMO.Documents.DocumentRevision
    field :content_source, Ecto.Enum, values: [:legacy, :dedicated], virtual: true
    field :creator_id, UUIDv7, virtual: true
    field :blocks, :any, virtual: true
    timestamps(updated_at: false)
  end
end
