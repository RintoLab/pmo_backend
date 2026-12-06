defmodule RintoPMO.EventBus.ApprovalCard do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "bus_approval_cards" do
    field :resource_type, :string
    field :resource_id, :binary_id
    field :revision_id, :binary_id
    field :target_id, :binary_id
    field :delivery_id, :binary_id
    field :bot_id, :binary_id
    field :binding_version, :integer
    field :kind, :string
    field :legacy, :boolean, default: false
    field :message_id, :string
    field :decision_revision_id, :binary_id
    field :job_id, :integer
    field :job_attempt, :integer, default: 0
    field :attempts, :integer, default: 0
    field :state, :string, default: "reserved"
    field :reason, :string
    field :uncertain, :boolean, default: false
  end
end
