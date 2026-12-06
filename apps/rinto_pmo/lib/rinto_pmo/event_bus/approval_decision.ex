defmodule RintoPMO.EventBus.ApprovalDecision do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:revision_id, :binary_id, autogenerate: false}
  schema "bus_approval_decisions" do
    field :receipt_id, :binary_id
    field :decision, :string
    field :reason, :string
  end
end
