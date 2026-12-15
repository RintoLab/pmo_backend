defmodule RintoPMO.Knowledge.Cases.Revision do
  @moduledoc false
  use RintoPMO, :schema

  schema "case_revisions" do
    field :case_id, UUIDv7
    field :version, :integer
    field :previous_revision_id, UUIDv7
    field :authored_by_id, UUIDv7
    field :authored_by, :map
    field :authored_at, :utc_datetime_usec
    field :authored_via, :string
    field :change_note, :string
    field :snapshot, :map
  end
end
