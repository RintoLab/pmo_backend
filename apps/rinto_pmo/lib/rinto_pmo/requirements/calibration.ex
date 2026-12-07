defmodule RintoPMO.Requirements.Calibration do
  @moduledoc "Read-only diagnostics and historical backtesting of completed requirement leaves."

  import Ecto.Query

  alias RintoPMO.Calendar
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Estimates, Requirement, RequirementLabel, StatusEntry, Timeline}

  @doc "Reads one snapshot of the requested system-wide population. Filters never broaden MCP grants."
  @spec report(map()) :: map()
  def report(filters) do
    from = DateTime.new!(filters.from, ~T[00:00:00])
    through = DateTime.new!(filters.to, ~T[23:59:59.999999])

    # Join the status at the requirement's current sequence, not every past
    # completion. Read the estimate, completion and log in the same statement.
    samples =
      from(r in Requirement,
        as: :requirement,
        join: completed in StatusEntry,
        on: completed.requirement_id == r.id and completed.sequence == r.status_sequence,
        join: entry in StatusEntry,
        on: entry.requirement_id == r.id and entry.sequence <= completed.sequence,
        where: is_nil(r.archived_at) and r.status == :completed,
        where: completed.to_status == :completed and completed.leaf_at_transition,
        where: completed.occurred_at >= ^from and completed.occurred_at <= ^through,
        where:
          not exists(
            from child in Requirement,
              where: child.parent_id == parent_as(:requirement).id and is_nil(child.archived_at),
              select: 1
          ),
        order_by: [r.id, entry.sequence],
        select: {
          struct(r, [
            :id,
            :estimate_optimistic,
            :estimate_likely,
            :estimate_pessimistic,
            :estimate_difficulty
          ]),
          map(entry, [:sequence, :from_status, :to_status, :occurred_at, :leaf_at_transition])
        }
      )
      |> for_project(filters.project_id)
      |> RequirementLabel.filter_requirements(filters.label_ids, filters.label_match)
      |> Repo.all()
      |> Enum.chunk_by(fn {r, _entry} -> r.id end)
      |> Enum.map(&sample/1)

    samples
    |> summarize(filters.split_on)
    |> Map.merge(%{filters: filters, complexity_available: false})
  end

  defp for_project(query, nil), do: query
  defp for_project(query, id), do: where(query, [r], r.project_id == ^id)

  defp sample([{requirement, _} | _] = rows) do
    entries = Enum.map(rows, &elem(&1, 1))
    completed_at = List.last(entries).occurred_at
    estimate = Estimates.current(requirement)

    %{
      completed_on: DateTime.to_date(completed_at),
      difficulty: estimate && estimate.difficulty,
      # RINTO-137: C is not persisted by the current requirements estimate
      # contract. Do not infer it or read it from an unrelated source.
      complexity: nil,
      expected: estimate && estimate.expected,
      actual: Timeline.completed_leaf_minutes(entries, completed_at)
    }
  end

  @doc false
  def summarize(samples, split_on) do
    %{
      overall: metrics(samples),
      weeks:
        groups(samples, &week_start/1, fn week, group ->
          Map.put(metrics(group), :week_start, week)
        end),
      difficulty_complexity: groups(samples, &{&1.difficulty, &1.complexity}, &band/2),
      backtest: backtest(samples, split_on)
    }
  end

  defp week_start(sample), do: sample.completed_on |> Calendar.monday_of() |> Date.to_iso8601()

  defp groups(samples, key, view) do
    samples
    |> Enum.group_by(key)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {key, group} -> view.(key, group) end)
  end

  defp band({difficulty, complexity}, samples) do
    pairs = Enum.filter(samples, &comparable?/1)

    Map.merge(metrics(samples, pairs), %{
      difficulty: difficulty,
      complexity: complexity,
      median_expected_minutes: median(pairs, :expected),
      median_actual_minutes: median(pairs, :actual)
    })
  end

  defp metrics(samples), do: metrics(samples, Enum.filter(samples, &comparable?/1))

  defp metrics(samples, pairs) do
    expected = Enum.sum_by(pairs, & &1.expected)
    actual = Enum.sum_by(pairs, & &1.actual)

    %{
      total: length(samples),
      comparable: length(pairs),
      missing_estimate: Enum.count(samples, &is_nil(&1.expected)),
      missing_actual: Enum.count(samples, &is_nil(&1.actual)),
      missing_complexity: Enum.count(samples, &is_nil(&1.complexity)),
      zero_baseline: Enum.count(samples, &(&1.expected == 0)),
      expected_minutes: if(pairs != [], do: expected),
      actual_minutes: if(pairs != [], do: actual),
      actual_to_expected_ratio: if(expected > 0, do: actual / expected),
      mean_absolute_error_minutes: mae(pairs, & &1.expected)
    }
  end

  defp comparable?(%{expected: expected, actual: actual}),
    do: is_number(expected) and expected > 0 and is_number(actual)

  defp median([], _field), do: nil

  defp median(pairs, field) do
    values = pairs |> Enum.map(&Map.fetch!(&1, field)) |> Enum.sort()
    count = length(values)
    middle = div(count, 2)

    if rem(count, 2) == 1,
      do: Enum.at(values, middle),
      else: (Enum.at(values, middle - 1) + Enum.at(values, middle)) / 2
  end

  defp backtest(_samples, nil), do: backtest_result(nil, [], [])

  defp backtest(samples, split_on) do
    {early, late} =
      samples
      |> Enum.filter(&eligible_for_backtest?/1)
      |> Enum.split_with(&Date.before?(&1.completed_on, split_on))

    backtest_result(split_on, early, late)
  end

  defp eligible_for_backtest?(sample) do
    sample.difficulty in Estimates.difficulties() and is_integer(sample.complexity) and
      sample.complexity in 1..5 and is_number(sample.expected) and is_number(sample.actual)
  end

  defp points(sample), do: sample.difficulty * sample.complexity

  defp backtest_result(split_on, early, late) do
    {minutes_per_point, product_mae, pert_mae} =
      if early != [] and late != [] do
        coefficient = Enum.sum_by(early, & &1.actual) / Enum.sum_by(early, &points/1)
        {coefficient, mae(late, &(points(&1) * coefficient)), mae(late, & &1.expected)}
      else
        {nil, nil, nil}
      end

    %{
      split_on: split_on,
      early_samples: length(early),
      late_samples: length(late),
      computable: not is_nil(minutes_per_point),
      minutes_per_point: minutes_per_point,
      product_mae_minutes: product_mae,
      pert_mae_minutes: pert_mae
    }
  end

  defp mae([], _predict), do: nil

  defp mae(samples, predict),
    do: Enum.sum_by(samples, &abs(&1.actual - predict.(&1))) / length(samples)
end
