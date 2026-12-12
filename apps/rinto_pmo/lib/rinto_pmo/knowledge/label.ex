defmodule RintoPMO.Knowledge.Label do
  @moduledoc false
  use RintoPMO, :schema

  schema "labels" do
    field :property_id, UUIDv7
    field :position, :integer
    field :name, :string
    field :value, :string
    timestamps()
  end

  def view(%__MODULE__{} = label),
    do: Map.take(label, [:id, :property_id, :name, :value, :position])
end
