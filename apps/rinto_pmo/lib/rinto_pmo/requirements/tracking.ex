defmodule RintoPMO.Requirements.Tracking do
  @moduledoc "Read models for work logs, current estimates and leaf-only rollups."
  import Ecto.Query

  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Requirement, StatusEntry, Timeline, Tree}

  def status_log(id) do
    read(id, fn requirement ->
      entries = Lifecycle.entries(id)
      cutoff = Lifecycle.cutoff(entries)

      %{
        requirement_id: requirement.id,
        status: requirement.status,
        status_sequence: requirement.status_sequence,
        as_of: cutoff,
        effective_minutes: effective_minutes(entries, cutoff),
        entries: Enum.map(entries, &StatusEntry.view/1)
      }
    end)
  end

  def summary(id) do
    read(id, fn requirement -> summaries_for([requirement])[id] end)
  end

  def summaries([]), do: %{}

  def summaries(requirements) do
    {:ok, result} =
      Repo.transact(fn ->
        Lifecycle.lock_tree_for_read()
        {:ok, summaries_for(requirements)}
      end)

    result
  end

  defp read(id, fun) do
    Repo.transact(fn ->
      Lifecycle.lock_tree_for_read()
      {:ok, fun.(Repo.get!(Requirement, id))}
    end)
  end

  defp summaries_for(requirements) do
    all = Tree.load()
    rows = Map.new(all, &{&1.id, &1})
    children = all |> Enum.reject(& &1.archived_at) |> Enum.group_by(& &1.parent_id)
    trees = Map.new(requirements, fn r -> {r.id, leaves(children, rows[r.id])} end)
    ids = trees |> Map.values() |> List.flatten() |> Enum.map(& &1.id) |> Enum.uniq()

    log =
      Repo.all(
        from e in StatusEntry,
          where: e.requirement_id in ^ids,
          order_by: [e.requirement_id, e.sequence]
      )
      |> Enum.group_by(& &1.requirement_id)

    cutoff =
      Lifecycle.cutoff(Enum.max_by(Map.values(log), &last_event_time/1, DateTime, fn -> [] end))

    elapsed =
      Map.new(ids, fn id ->
        {id, Timeline.effective_microseconds(Map.get(log, id, []), cutoff)}
      end)

    Map.new(requirements, fn r ->
      view =
        if Map.get(children, r.id, []) == [],
          do: leaf_view(rows[r.id], Map.get(log, r.id, []), cutoff, elapsed[r.id]),
          else: aggregate(trees[r.id], elapsed, cutoff)

      {r.id, view}
    end)
  end

  defp last_event_time(entries), do: List.last(entries).occurred_at

  defp leaves(children, node) do
    case Map.get(children, node.id, []) do
      [] -> [node]
      nodes -> Enum.flat_map(nodes, &leaves(children, &1))
    end
  end

  defp leaf_view(requirement, entries, cutoff, elapsed) do
    latest = List.last(entries)

    %{
      kind: :leaf,
      as_of: cutoff,
      status_since: if(latest, do: latest.occurred_at, else: nil),
      effective_minutes: Timeline.minutes(elapsed),
      estimate: Estimates.current(requirement)
    }
  end

  defp aggregate(leaves, elapsed, cutoff) do
    # Done and failed leaves stay in the budget. Cancelled leaves contribute only actual time.
    budget_leaves = Enum.reject(leaves, &(&1.status == :cancelled))
    {estimate, missing} = Estimates.rollup(budget_leaves)

    %{
      kind: :aggregate,
      as_of: cutoff,
      total_leaves: length(leaves),
      completed_leaves: Enum.count(leaves, &(&1.status == :done)),
      failed_leaves: Enum.count(leaves, &(&1.status == :failed)),
      cancelled_leaves: Enum.count(leaves, &(&1.status == :cancelled)),
      missing_estimates: missing,
      estimate: estimate,
      effective_minutes: leaves |> Enum.sum_by(&elapsed[&1.id]) |> Timeline.minutes()
    }
  end

  defp effective_minutes(entries, cutoff) do
    entries |> Timeline.effective_microseconds(cutoff) |> Timeline.minutes()
  end
end
