defmodule RintoPMO.MCPCredentials.GrantChange do
  @moduledoc false
  use RintoPMO, :schema

  @primary_key false
  schema "mcp_grant_changes" do
    field :credential_id, UUIDv7, primary_key: true
    field :grant_revision, :integer, primary_key: true
    field :actor_id, UUIDv7
    field :manager_id, UUIDv7
    field :intent, :string
    field :previous_keys, {:array, :string}
    field :capability_keys, {:array, :string}
    timestamps(updated_at: false)
  end
end
