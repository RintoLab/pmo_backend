defmodule RintoPMO.Requirements.Timeline do
  @moduledoc "Effective processing intervals derived from the sequential requirement log."

  @processing [:analyzing, :executing, :accepting]

  def effective_microseconds(entries, cutoff) do
    entries
    |> Enum.zip(Enum.drop(entries, 1) ++ [nil])
    |> Enum.reduce(0, fn
      {entry, next}, total when entry.to_status in @processing ->
        stop = if next, do: earlier(next.occurred_at, cutoff), else: cutoff
        total + max(0, DateTime.diff(stop, entry.occurred_at, :microsecond))

      _, total ->
        total
    end)
  end

  def seconds(microseconds), do: microseconds / 1_000_000
  def minutes(microseconds), do: microseconds / 60_000_000

  defp earlier(a, b), do: if(DateTime.before?(a, b), do: a, else: b)
end
