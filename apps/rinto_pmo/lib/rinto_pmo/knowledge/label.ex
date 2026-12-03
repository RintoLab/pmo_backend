defmodule RintoPMO.Knowledge.Label do
  @moduledoc false
  use RintoPMO, :schema

  schema "labels" do
    field :name, :string
    field :value, :string
  end

  def view(%__MODULE__{} = label), do: Map.take(label, [:id, :name, :value])
end
