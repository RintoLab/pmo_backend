defmodule RintoPMO.Documents.RevisionEvent do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "document_revision_events" do
    field :revision_id, UUIDv7, primary_key: true
    field :document_id, UUIDv7
    field :parent_revision_id, UUIDv7
    field :creator_id, UUIDv7
    field :source, Ecto.Enum, values: [:create, :direct, :manual]
    field :inserted_at, :utc_datetime_usec
  end
end
