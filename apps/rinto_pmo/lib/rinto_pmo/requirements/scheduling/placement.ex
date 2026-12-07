defmodule RintoPMO.Requirements.Scheduling.Placement do
  @moduledoc false

  alias RintoPMO.Calendar

  @type slot :: %{day: Date.t(), minutes: non_neg_integer()}
  @type availability :: %{calendar: Calendar.t(), days: Date.Range.t(), used: map()}

  @doc "Finds an entire slot before claiming any capacity."
  @spec find(availability(), non_neg_integer()) :: {:ok, [slot()]} | :no_capacity
  def find(%{days: %Date.Range{first: start}}, 0), do: {:ok, [%{day: start, minutes: 0}]}

  def find(%{days: days} = available, minutes) do
    full_day = Calendar.daily_capacity()

    if minutes <= full_day,
      do: find_single(days, available, minutes),
      else: find_run(days, available, minutes, full_day)
  end

  defp find_single(days, available, minutes) do
    case Enum.find(days, &(remaining(available, &1) >= minutes)) do
      nil -> :no_capacity
      day -> {:ok, [%{day: day, minutes: minutes}]}
    end
  end

  defp find_run(days, available, minutes, full_day) do
    days
    |> Enum.reduce_while({minutes, []}, fn day, {left, run} ->
      capacity = Calendar.capacity_on(available.calendar, day)
      free = remaining(available, day, capacity)

      cond do
        capacity == 0 -> {:cont, {left, run}}
        free == 0 -> {:cont, {minutes, []}}
        run == [] and free < full_day -> {:cont, {minutes, []}}
        free >= left -> {:halt, {:ok, Enum.reverse([%{day: day, minutes: left} | run])}}
        true -> {:cont, {left - free, [%{day: day, minutes: free} | run]}}
      end
    end)
    |> case do
      {:ok, slots} -> {:ok, slots}
      {_remaining, _incomplete_run} -> :no_capacity
    end
  end

  defp remaining(available, day),
    do: remaining(available, day, Calendar.capacity_on(available.calendar, day))

  defp remaining(%{used: used}, day, capacity), do: max(capacity - Map.get(used, day, 0), 0)

  @spec reserve(availability(), [slot()]) :: availability()
  def reserve(available, slots) do
    used =
      Enum.reduce(slots, available.used, fn %{day: day, minutes: minutes}, used ->
        Map.update(used, day, minutes, &(&1 + minutes))
      end)

    %{available | used: used}
  end
end
