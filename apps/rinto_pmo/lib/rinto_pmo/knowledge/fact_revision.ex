defmodule RintoPMO.Knowledge.FactRevision do
  @moduledoc false
  use RintoPMO, :schema

  schema "fact_revisions" do
    field :fact_id, UUIDv7
    field :base_revision_id, UUIDv7
    field :statement, :string
    field :evidence, :string
    field :proposed_at, :utc_datetime_usec
    field :proposed_via, :map
    field :confirmed_at, :utc_datetime_usec
    field :confirmed_by, UUIDv7

    field :embedding, Pgvector.Ecto.Vector
    field :embedding_failures, :integer, default: 0
    field :embedding_retry_at, :utc_datetime_usec
  end
end
