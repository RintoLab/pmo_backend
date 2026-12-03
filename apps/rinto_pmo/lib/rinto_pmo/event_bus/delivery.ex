defmodule RintoPMO.EventBus.Delivery do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "bus_deliveries" do
    field :rule_id, :binary_id
    field :attempt_offset, :integer, default: 0
    field :instance_id, :binary_id
    field :target_id, :binary_id
    field :channel, :string
    field :job_id, :integer
    field :job_attempt, :integer
    field :attempts, :integer, default: 0
    field :outcome, :string, default: "pending"
    field :reason, :string
    field :uncertain, :boolean, default: false
  end
end
