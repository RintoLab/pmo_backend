defmodule RintoPMO.Properties.Property do
  @moduledoc false
  use RintoPMO, :schema

  schema "properties" do
    field :name, :string
    field :name_norm, :string, read_after_writes: true
    field :value_type, :string, default: "multi_select"
    field :lock_version, :integer, default: 1
    has_many :options, RintoPMO.Knowledge.Label
    timestamps()
  end
end
