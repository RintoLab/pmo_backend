defmodule RintoPMO.Reviews.DocumentRevision do
  @moduledoc "An immutable snapshot of a directly saved review document."
  use RintoPMO, :schema

  schema "review_document_revisions" do
    field :title, :string
    field :markdown, :string
    field :version, :integer
    belongs_to :document, RintoPMO.Reviews.ReviewDocument
    timestamps(updated_at: false)
  end
end
