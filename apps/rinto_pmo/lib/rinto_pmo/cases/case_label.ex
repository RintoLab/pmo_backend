defmodule RintoPMO.Cases.CaseLabel do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Cases.Case
  alias RintoPMO.Knowledge.Label

  @primary_key false
  schema "case_labels" do
    belongs_to :case, Case, primary_key: true
    belongs_to :label, Label, primary_key: true
  end
end
