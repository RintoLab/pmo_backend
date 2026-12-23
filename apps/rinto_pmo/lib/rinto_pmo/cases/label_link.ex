defmodule RintoPMO.Cases.LabelLink do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "case_labels" do
    belongs_to :case, RintoPMO.Cases.Case, primary_key: true
    field :label_id, UUIDv7, primary_key: true
  end
end
