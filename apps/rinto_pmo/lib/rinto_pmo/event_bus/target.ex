defmodule RintoPMO.EventBus.Target do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "bus_targets" do
    field :logical_id, :binary_id
    field :current, :boolean, default: true
    field :name, :string
    field :last_test, :map
    field :bot_id, :binary_id
    field :binding_version, :integer
    field :host, :string
    field :destination, :binary, redact: true
    field :channel, :string
    field :enabled, :boolean, default: true
  end
end
