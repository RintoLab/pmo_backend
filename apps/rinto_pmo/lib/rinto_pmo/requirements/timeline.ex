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

  @doc "Effective minutes only when the completed log provides reliable single-leaf intervals."
  def completed_leaf_minutes([%{sequence: 1, to_status: :waiting_analysis} | _] = entries, cutoff) do
    intervals = Enum.zip(entries, Enum.drop(entries, 1))

    if Enum.all?(intervals, &valid_interval?/1) and
         Enum.any?(intervals, fn {entry, _} -> entry.to_status in @processing end) do
      entries |> effective_microseconds(cutoff) |> minutes()
    end
  end

  def completed_leaf_minutes(_entries, _cutoff), do: nil

  defp valid_interval?({entry, next}) do
    next.sequence == entry.sequence + 1 and next.from_status == entry.to_status and
      not DateTime.before?(next.occurred_at, entry.occurred_at) and
      (entry.to_status not in @processing or
         (entry.leaf_at_transition and next.leaf_at_transition))
  end

  def seconds(microseconds), do: microseconds / 1_000_000
  def minutes(microseconds), do: microseconds / 60_000_000

  defp earlier(a, b), do: if(DateTime.before?(a, b), do: a, else: b)
end
