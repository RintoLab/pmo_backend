defmodule RintoPMO.Requirements.Estimates do
  @moduledoc "Last complete estimate of a leaf's total effective processing time."
  import Ecto.Query

  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Lifecycle, Requirement, Tree}
  alias RintoPMO.Requirements.Scheduling.Reservations

  @difficulties [1, 2, 3, 5, 8, 13, 21]
  @max_minutes 2_147_483_647

  defguardp ordered_minutes(o, l, p)
            when is_integer(o) and is_integer(l) and is_integer(p) and
                   o >= 0 and o <= l and l <= p and p <= @max_minutes

  def difficulties, do: @difficulties
  def max_minutes, do: @max_minutes

  @spec replace(Ecto.UUID.t(), map()) ::
          {:ok, map()}
          | {:error,
             :invalid_requirement_estimate
             | :requirement_not_leaf
             | :requirement_read_only
             | :schedule_no_capacity}
  def replace(id, attrs) do
    with {:ok, estimate} <- parse(attrs) do
      Repo.transact(fn -> replace_locked(id, estimate) end)
    end
  end

  defp replace_locked(id, estimate) do
    Lifecycle.lock_project_for(id)
    requirement = Repo.get!(Requirement, id)

    estimate = with_expected(estimate)

    with :ok <- Lifecycle.writable(requirement),
         :ok <- require_leaf(requirement),
         :ok <- reestimate_if_changed(requirement, estimate.expected) do
      store(id, estimate)
    end
  end

  defp reestimate_if_changed(requirement, expected) do
    case current(requirement) do
      %{expected: ^expected} -> :ok
      _ -> Reservations.reestimate(requirement, expected)
    end
  end

  defp parse(
         %{
           "optimistic" => o,
           "likely" => l,
           "pessimistic" => p,
           "difficulty" => d,
           "complexity" => c
         } = attrs
       )
       when map_size(attrs) == 5 and ordered_minutes(o, l, p) and d in @difficulties and
              is_integer(c) and c in 1..5 do
    {:ok, %{optimistic: o, likely: l, pessimistic: p, difficulty: d, complexity: c}}
  end

  defp parse(_), do: {:error, :invalid_requirement_estimate}

  defp require_leaf(requirement) do
    if Tree.leaf?(requirement.id), do: :ok, else: {:error, :requirement_not_leaf}
  end

  defp store(id, estimate) do
    # A single update replaces the whole group. No timestamps, counters, event
    # receipts or other business writes are needed to accept an estimate.
    # In particular, updated_at and the requirement sort order stay unchanged.
    {1, _} =
      Repo.update_all(from(r in Requirement, where: r.id == ^id),
        set: [
          estimate_optimistic: estimate.optimistic,
          estimate_likely: estimate.likely,
          estimate_pessimistic: estimate.pessimistic,
          estimate_difficulty: estimate.difficulty,
          estimate_complexity: estimate.complexity
        ]
      )

    {:ok, estimate}
  end

  @doc false
  def clear_parent(nil), do: :ok

  def clear_parent(id) do
    # Called under the same project lock as replace/2. A former leaf's value is
    # not a parent estimate and there is no historical estimate to preserve.
    if Repo.exists?(from r in Requirement, where: r.id == ^id and not is_nil(r.planned_start_on)),
      do: Reservations.clear([id])

    Repo.update_all(
      from(r in Requirement, where: r.id == ^id and not is_nil(r.estimate_optimistic)),
      set: [
        estimate_optimistic: nil,
        estimate_likely: nil,
        estimate_pessimistic: nil,
        estimate_difficulty: nil,
        estimate_complexity: nil
      ]
    )

    :ok
  end

  # A leaf's estimate is independent of its lifecycle and elapsed time.
  def current(%Requirement{estimate_optimistic: nil}), do: nil

  def current(%Requirement{} = requirement) do
    with_expected(%{
      optimistic: requirement.estimate_optimistic,
      likely: requirement.estimate_likely,
      pessimistic: requirement.estimate_pessimistic,
      difficulty: requirement.estimate_difficulty,
      complexity: requirement.estimate_complexity
    })
  end

  def rollup(leaves) do
    known = Enum.reject(leaves, &is_nil(&1.estimate_optimistic))
    missing = length(leaves) - length(known)
    {time_sum(known, missing), missing}
  end

  defp time_sum([], missing) when missing > 0, do: nil

  defp time_sum(known, _) do
    known
    |> Enum.reduce(%{optimistic: 0, likely: 0, pessimistic: 0}, fn r, acc ->
      %{
        optimistic: acc.optimistic + r.estimate_optimistic,
        likely: acc.likely + r.estimate_likely,
        pessimistic: acc.pessimistic + r.estimate_pessimistic
      }
    end)
    |> with_expected()
  end

  defp with_expected(%{optimistic: o, likely: l, pessimistic: p} = estimate) do
    # Exact round/1 for non-negative inputs, including large aggregate sums.
    Map.put(estimate, :expected, div(o + 4 * l + p + 3, 6))
  end
end
