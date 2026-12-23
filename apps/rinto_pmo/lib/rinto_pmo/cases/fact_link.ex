defmodule RintoPMO.Cases.FactLink do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "case_facts" do
    belongs_to :case, RintoPMO.Cases.Case, primary_key: true
    belongs_to :fact, RintoPMO.Knowledge.Fact, primary_key: true
  end
end
