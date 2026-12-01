defmodule RintoPMO.EventBus.Instance do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "bus_instances" do
    field :receipt_id, :binary_id
    field :triggered_at, :utc_datetime_usec
    field :result, :string
  end
end
