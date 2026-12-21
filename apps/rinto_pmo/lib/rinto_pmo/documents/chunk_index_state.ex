defmodule RintoPMO.Documents.ChunkIndexState do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "document_chunk_indexes" do
    field :revision_id, UUIDv7, primary_key: true
    field :index_profile, :string, primary_key: true
    field :state, Ecto.Enum, values: [:building, :ready, :failed], default: :building
  end
end
