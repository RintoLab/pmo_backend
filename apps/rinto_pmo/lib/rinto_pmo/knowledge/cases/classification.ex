defmodule RintoPMO.Knowledge.Cases.Classification do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "case_revision_labels" do
    field :revision_id, UUIDv7
    field :label_id, UUIDv7
    field :property_id, UUIDv7
    field :name, :string
    field :value, :string
  end
end
