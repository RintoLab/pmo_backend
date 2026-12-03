defmodule RintoPMO.Knowledge.FactLabel do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Knowledge.{Fact, Label}

  @primary_key false
  schema "fact_labels" do
    belongs_to :fact, Fact, primary_key: true
    belongs_to :label, Label, primary_key: true
  end
end
