defmodule RintoPMO.Knowledge.Fact do
  @moduledoc false
  use RintoPMO, :schema

  import Ecto.Query

  alias RintoPMO.Knowledge.FactRevision

  schema "facts" do
    field :type, Ecto.Enum, values: [:fact, :habit], default: :fact
    field :content_source, Ecto.Enum, values: [:legacy, :dedicated], default: :legacy
    field :document_id, UUIDv7
    field :habit_reference, :string
    field :habit_content_seq, :integer
    field :actor_id, UUIDv7
    field :registered_at, :utc_datetime_usec
    field :registered_via, :map
    field :current_revision_id, UUIDv7
    field :pending_revision_id, UUIDv7
    field :archived_at, :utc_datetime_usec
    field :archived_by, UUIDv7
    field :archived_via, :map

    has_many :revisions, FactRevision, preload_order: [asc: :id]
  end

  def of_type(type) when type in [:fact, :habit],
    do: from(f in __MODULE__, where: f.type == ^type)
end
