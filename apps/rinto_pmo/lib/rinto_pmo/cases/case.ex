defmodule RintoPMO.Cases.Case do
  @moduledoc false
  use RintoPMO, :schema

  schema "cases" do
    belongs_to :document, RintoPMO.Documents.Document
    field :pending_delete, :boolean, default: false
    timestamps()
  end
end
