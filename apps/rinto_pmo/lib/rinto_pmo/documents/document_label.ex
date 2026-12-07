defmodule RintoPMO.Documents.DocumentLabel do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Documents.Document
  alias RintoPMO.Knowledge.Label

  @primary_key false
  schema "document_labels" do
    belongs_to :document, Document, primary_key: true
    belongs_to :label, Label, primary_key: true
  end
end
