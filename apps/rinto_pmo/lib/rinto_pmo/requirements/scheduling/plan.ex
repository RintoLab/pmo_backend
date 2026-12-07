defmodule RintoPMO.Requirements.Scheduling.Plan do
  @moduledoc false

  alias RintoPMO.Calendar
  alias RintoPMO.Requirements.Scheduling.Reservations

  @type allocation :: %{requirement_id: Ecto.UUID.t(), day: Date.t(), minutes: non_neg_integer()}
  @type day :: %{
          day: Date.t(),
          capacity: non_neg_integer(),
          calendar_known: boolean(),
          allocated: non_neg_integer(),
          conflict_minutes: non_neg_integer(),
          allocations: [allocation()]
        }

  @spec build(Date.t(), Date.t()) :: [day()]
  def build(from, to) do
    calendar = Calendar.load(from, to)
    rows = Enum.group_by(Reservations.list(from, to), & &1.day)

    for day <- Date.range(from, to) do
      allocations = Map.get(rows, day, [])
      capacity = Calendar.capacity_on(calendar, day)
      allocated = Enum.sum_by(allocations, & &1.minutes)

      %{
        day: day,
        capacity: capacity,
        calendar_known: Calendar.known?(calendar, day),
        allocated: allocated,
        conflict_minutes: max(allocated - capacity, 0),
        allocations: allocations
      }
    end
  end
end
