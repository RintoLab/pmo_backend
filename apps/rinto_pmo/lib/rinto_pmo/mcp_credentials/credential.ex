defmodule RintoPMO.MCPCredentials.Credential do
  @moduledoc false
  use RintoPMO, :schema

  alias RintoPMO.Actors.Actor

  @type t :: %__MODULE__{}

  schema "mcp_credentials" do
    belongs_to :actor, Actor
    belongs_to :issued_by, Actor
    belongs_to :revoked_by, Actor
    field :digest, :binary, redact: true
    field :capability_keys, {:array, :string}
    field :grant_revision, :integer, default: 1
    field :revoked_at, :utc_datetime_usec
    timestamps(updated_at: false)
  end
end
