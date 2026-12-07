defmodule RintoPMO.Requirements.Scheduling.Plan do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Calendar
  alias RintoPMO.Projects.Project
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Estimates, Requirement, Tree}

  @type allocation :: %{requirement_id: Ecto.UUID.t(), day: Date.t(), minutes: non_neg_integer()}
  @type day :: %{
          day: Date.t(),
          capacity: non_neg_integer(),
          calendar_known: boolean(),
          allocated: non_neg_integer(),
          allocations: [allocation()]
        }

  @spec build(Date.t(), Date.t()) :: [day()]
  def build(from, to) do
    pending = candidates(to) |> Enum.chunk_by(& &1.planned_start_on)

    first =
      case pending do
        [[first | _] | _] -> Enum.min([first.planned_start_on, from], Date)
        [] -> from
      end

    calendar = Calendar.load(first, to)
    walk(first, from, to, pending, :gb_trees.empty(), calendar, [])
  end

  defp candidates(to) do
    # Read the full hierarchy of relevant active projects in one statement:
    # an unscheduled ancestor or child can still affect eligibility.
    Repo.all(
      from r in Requirement,
        join: p in Project,
        on: p.id == r.project_id and p.status == :active,
        where:
          p.id in subquery(
            from planned in Requirement,
              where: planned.planned_start_on <= ^to,
              select: planned.project_id
          )
    )
    |> Enum.group_by(& &1.project_id)
    |> Enum.flat_map(fn {_project, tree} ->
      roots = for r <- tree, is_nil(r.parent_id), do: r.id
      Tree.open_structural_leaves(tree, roots)
    end)
    |> Enum.filter(fn
      %Requirement{planned_start_on: %Date{} = day, estimate_optimistic: estimate}
      when is_integer(estimate) ->
        not Date.after?(day, to)

      %Requirement{} ->
        false
    end)
    |> Enum.sort_by(& &1.planned_start_on, Date)
  end

  defp walk(day, from, to, pending, active, calendar, days) do
    day = skip_idle_prefix(day, from, pending, :gb_trees.is_empty(active))
    {pending, active, zeroes} = activate(day, pending, active)
    capacity = Calendar.capacity_on(calendar, day)
    {active, remaining, allocations} = fill(active, day, capacity, zeroes)

    days =
      if Date.before?(day, from) do
        days
      else
        [
          %{
            day: day,
            capacity: capacity,
            calendar_known: Calendar.known?(calendar, day),
            allocated: capacity - remaining,
            allocations: Enum.reverse(allocations)
          }
          | days
        ]
      end

    if day == to do
      Enum.reverse(days)
    else
      walk(Date.add(day, 1), from, to, pending, active, calendar, days)
    end
  end

  # Do not materialize earlier days or revisit them once no work is eligible.
  # Still replay the allocated prefix, so a Monday-only read agrees exactly
  # with a Friday-to-Monday read.
  defp skip_idle_prefix(day, from, pending, true) do
    next =
      case pending do
        [[first | _] | _] -> first.planned_start_on
        [] -> from
      end

    if Date.before?(day, from), do: Enum.min([next, from], Date), else: day
  end

  defp skip_idle_prefix(day, _from, _pending, false), do: day

  defp activate(day, [[%{planned_start_on: day} | _] = due | pending], active) do
    {active, zeroes} =
      Enum.reduce(due, {active, []}, fn r, {active, zeroes} ->
        case Estimates.current(r).expected do
          0 -> {active, [allocation(r.id, day, 0) | zeroes]}
          minutes -> {:gb_trees.insert(rank(r), minutes, active), zeroes}
        end
      end)

    {pending, active, zeroes}
  end

  defp activate(_day, pending, active), do: {pending, active, []}

  defp rank(r) do
    {r.priority, Date.to_gregorian_days(r.planned_start_on),
     DateTime.to_unix(r.inserted_at, :microsecond), r.id}
  end

  defp fill(active, _day, 0, allocations), do: {active, 0, allocations}

  defp fill(active, day, available, allocations) do
    if :gb_trees.is_empty(active) do
      {active, available, allocations}
    else
      {{_, _, _, id} = key, remaining, active} = :gb_trees.take_smallest(active)
      used = min(available, remaining)
      allocations = [allocation(id, day, used) | allocations]

      if used < remaining do
        {:gb_trees.insert(key, remaining - used, active), 0, allocations}
      else
        fill(active, day, available - used, allocations)
      end
    end
  end

  defp allocation(id, day, minutes), do: %{requirement_id: id, day: day, minutes: minutes}
end
