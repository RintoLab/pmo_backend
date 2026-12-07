defmodule RintoPMO.Requirements.Scheduling.Allocation do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "requirement_schedule_allocations" do
    field :requirement_id, UUIDv7, primary_key: true
    field :day, :date, primary_key: true
    field :minutes, :integer
  end
end
