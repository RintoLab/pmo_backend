defmodule RintoPMO.Knowledge.Fact do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Knowledge.FactRevision

  schema "project_facts" do
    field :project_id, UUIDv7
    field :actor_id, UUIDv7
    field :subject, :string
    field :applies_to, :string
    field :registered_at, :utc_datetime_usec
    field :registered_via, :map
    field :current_revision_id, UUIDv7
    field :archived_at, :utc_datetime_usec
    field :archived_by, UUIDv7
    field :archived_via, :map

    has_many :revisions, FactRevision, preload_order: [asc: :id]
  end
end
