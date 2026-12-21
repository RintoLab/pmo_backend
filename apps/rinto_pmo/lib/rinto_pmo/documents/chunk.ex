defmodule RintoPMO.Documents.Chunk do
  @moduledoc false
  use RintoPMO, :schema

  schema "document_chunks" do
    field :document_id, UUIDv7
    field :revision_id, UUIDv7
    field :document_block_id, UUIDv7
    field :start_byte, :integer
    field :end_byte, :integer
    field :index_profile, :string
    field :embedding, Pgvector.Ecto.Vector
  end
end
