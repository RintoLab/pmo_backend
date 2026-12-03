defmodule RintoPMO.EventBus.Rule do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "bus_rules" do
    field :rule_id, :binary_id
    field :source, :string
    field :inbound_webhook_id, :binary_id
    field :type, :string
    field :target_id, :binary_id
    field :enabled, :boolean, default: true
  end
end
