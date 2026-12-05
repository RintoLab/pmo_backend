defmodule RintoPMO.Knowledge.FactExploration do
  @moduledoc false
  use RintoPMO, :schema

  schema "fact_exploration_requests" do
    field :fact_id, UUIDv7
    field :revision_id, UUIDv7
  end
end
