defmodule RintoPMO.Cases.CaseKnowledgeLink do
  @moduledoc false
  use RintoPMO, :schema

  schema "case_knowledge_links" do
    field :case_id, UUIDv7
    field :knowledge_id, UUIDv7
    field :created_at, :utc_datetime_usec
    field :actor_id, UUIDv7
    field :channel, :string
  end
end
