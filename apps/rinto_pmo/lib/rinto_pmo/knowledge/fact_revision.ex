defmodule RintoPMO.Knowledge.FactRevision do
  @moduledoc false
  use RintoPMO, :schema

  schema "fact_revisions" do
    field :fact_id, UUIDv7
    field :habit_content_seq, :integer
    field :base_revision_id, UUIDv7
    field :content_document_id, UUIDv7
    field :document_revision_id, UUIDv7
    field :status, Ecto.Enum, values: [:pending, :confirmed, :rejected], default: :pending
    field :subject, :string
    field :applies_to, :string
    field :snapshot_backfilled, :boolean, default: false
    field :statement, :string
    field :evidence, :string
    field :proposed_at, :utc_datetime_usec
    field :proposed_via, :map
    field :reviewed_at, :utc_datetime_usec
    field :reviewed_by, UUIDv7

    field :embedding, Pgvector.Ecto.Vector
    field :embedding_failures, :integer, default: 0
    field :embedding_retry_at, :utc_datetime_usec
  end
end
