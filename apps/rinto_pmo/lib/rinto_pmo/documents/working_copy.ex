defmodule RintoPMO.Documents.WorkingCopy do
  @moduledoc false
  use RintoPMO, :schema

  schema "document_working_copies" do
    belongs_to :document, RintoPMO.Documents.Document
    belongs_to :base_revision, RintoPMO.Documents.DocumentRevision
    belongs_to :actor, RintoPMO.Actors.Actor
    field :version, :integer, default: 0
    field :body, :map
    field :pending, {:array, :map}, default: []
    timestamps()
  end
end
