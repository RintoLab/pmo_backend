defmodule RintoPMO.EventBus.Target do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "bus_targets" do
    field :channel, :string
    field :enabled, :boolean, default: true
  end
end
