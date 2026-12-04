defmodule RintoPMO.WorksetPrototypes.Asset do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "workset_prototype_files" do
    belongs_to :prototype, RintoPMO.WorksetPrototypes.Prototype, primary_key: true
    field :path, :string, primary_key: true
    field :bytes, :binary
  end
end
