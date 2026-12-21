defmodule RintoPMO.EventBus.ChannelMessage do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "bus_channel_messages" do
    field :channel_id, :binary_id, primary_key: true
    field :seq, :integer, primary_key: true
    field :delivery_id, :binary_id
    field :read_at, :utc_datetime_usec
  end
end
