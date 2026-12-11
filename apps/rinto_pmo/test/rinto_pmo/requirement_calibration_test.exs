defmodule RintoPMO.RequirementCalibrationTest do
  use ExUnit.Case, async: true

  alias RintoPMO.Requirements.{Calibration, Timeline}

  @early ~D[2026-02-01]
  @split ~D[2026-02-02]

  test "fits only the early cohort, then compares both methods on the same late leaves" do
    early = sample(@early, 2, 2, 35, 40)
    late = sample(@split, 3, 2, 75, 65)

    # These rows must not participate in either method even with usable PERT
    # data (unknown C), a usable product (no estimate), or neither actual.
    non_trial = [
      sample(@early, 2, nil, 25, 100_000),
      sample(@split, 3, 2, nil, 500),
      sample(@split, 3, 2, 1500, nil),
      sample(@split, 3, nil, 25, 500)
    ]

    result = fn late ->
      Calibration.summarize([early, late | non_trial], @split).backtest
    end

    assert %{
             split_on: @split,
             early_samples: 1,
             late_samples: 1,
             computable: true,
             minutes_per_point: 10.0,
             product_mae_minutes: 5.0,
             pert_mae_minutes: 10.0
           } = result.(late)

    assert %{
             minutes_per_point: 10.0,
             product_mae_minutes: 20.0,
             pert_mae_minutes: 5.0
           } = result.(%{late | actual: 80})
  end

  test "uses the ratio of early totals and retains fractional predictions" do
    two_points = sample(@early, 2, 1, 10, 7)
    one_point = sample(@early, 1, 1, 10, 1)
    # 8/3 minutes per point. Against 3 minutes, each method misses by 1/3 and 1.
    later = sample(@split, 1, 1, 2, 3)
    result = Calibration.summarize([two_points, one_point, later], @split).backtest

    assert result.early_samples == 2
    assert_in_delta result.minutes_per_point, 8 / 3, 1.0e-10
    assert_in_delta result.product_mae_minutes, 1 / 3, 1.0e-10
    assert result.pert_mae_minutes == 1.0
  end

  test "separates D × C bands, unknowns, missing actuals, and actual zero" do
    samples = [
      sample(@early, 3, 1, 20, 30),
      sample(@early, 3, 1, 40, 30),
      sample(@early, 3, 2, 20, 0),
      sample(@split, 3, 2, 0, 5),
      sample(@split, 3, 2, 50, nil),
      sample(@split, 3, nil, 20, 10),
      sample(@split, nil, nil, nil, nil)
    ]

    result = Calibration.summarize(samples, @split)

    assert %{
             total: 7,
             comparable: 4,
             missing_estimate: 1,
             missing_actual: 2,
             missing_complexity: 2,
             zero_baseline: 1,
             expected_minutes: 100,
             actual_minutes: 70,
             actual_to_expected_ratio: 0.7,
             mean_absolute_error_minutes: 12.5
           } = result.overall

    assert [
             %{week_start: "2026-01-26", total: 3},
             %{week_start: "2026-02-02", total: 4}
           ] = result.weeks

    assert [
             %{
               difficulty: 3,
               complexity: 1,
               comparable: 2,
               actual_to_expected_ratio: 1.0,
               mean_absolute_error_minutes: 10.0,
               median_expected_minutes: 30.0,
               median_actual_minutes: 30.0
             },
             %{
               difficulty: 3,
               complexity: 2,
               comparable: 1,
               actual_minutes: 0,
               median_actual_minutes: 0
             },
             %{difficulty: 3, complexity: nil, comparable: 1},
             %{difficulty: nil, complexity: nil, comparable: 0, median_actual_minutes: nil}
           ] = result.difficulty_complexity
  end

  test "no comparable results or no disjoint cohorts are not a successful zero-error result" do
    unknown = sample(@split, 3, nil, 12, nil)

    assert %{total: 0, actual_to_expected_ratio: nil, mean_absolute_error_minutes: nil} =
             Calibration.summarize([], @split).overall

    assert %{comparable: 0, actual_minutes: nil, expected_minutes: nil} =
             Calibration.summarize([unknown], @split).overall

    later_only = sample(@split, 2, 3, 24, 12)

    assert %{
             early_samples: 0,
             late_samples: 1,
             computable: false,
             minutes_per_point: nil,
             product_mae_minutes: nil,
             pert_mae_minutes: nil
           } =
             Calibration.summarize([later_only], @split).backtest

    assert %{split_on: nil, computable: false} = Calibration.summarize([later_only], nil).backtest
  end

  test "effective minutes need a continuous log whose processing stays on the leaf" do
    start = ~U[2026-02-01 15:00:00.000000Z]
    at = fn minutes -> DateTime.add(start, minutes, :minute) end

    log = fn minutes, parents ->
      [
        {nil, :backlog},
        {:backlog, :in_design},
        {:in_design, :todo},
        {:todo, :in_progress},
        {:in_progress, :todo},
        {:todo, :in_progress},
        {:in_progress, :done}
      ]
      |> Enum.with_index(1)
      |> Enum.map(fn {{from, to}, sequence} ->
        %{
          sequence: sequence,
          from_status: from,
          to_status: to,
          occurred_at: at.(Enum.fetch!(minutes, sequence - 1)),
          reported_minutes: nil,
          leaf_at_transition: sequence not in parents
        }
      end)
    end

    overnight = [0, 10, 25, 30, 90, 1500, 1515]

    # Design and two execution intervals count; the overnight pause does not.
    assert Timeline.completed_leaf_minutes(log.(overnight, []), at.(1515)) == 90.0

    # Leaving a processing stage at the same instant is a real zero, not missing.
    assert Timeline.completed_leaf_minutes(log.([0, 10, 10, 30, 30, 1500, 1500], []), at.(1515)) ==
             0.0

    # A requirement that gained a child inside a processing interval has no
    # reliable single-leaf interval, so nothing is reported for it.
    assert is_nil(Timeline.completed_leaf_minutes(log.(overnight, [3]), at.(1515)))

    # A log that does not start at creation is not reconstructed.
    assert is_nil(Timeline.completed_leaf_minutes(tl(log.(overnight, [])), at.(1515)))
  end

  test "accumulates microseconds before conversion, including consecutive timing states" do
    start = ~U[2026-02-01 15:00:00.000000Z]
    middle = DateTime.add(start, 30, :second)
    finish = DateTime.add(middle, 30, :second)

    entries = [
      %{to_status: :in_progress, occurred_at: start, reported_minutes: nil},
      %{to_status: :in_design, occurred_at: middle, reported_minutes: nil},
      %{to_status: :done, occurred_at: finish, reported_minutes: nil}
    ]

    assert Timeline.effective_microseconds(entries, finish) == 60_000_000
  end

  defp sample(day, d, c, e, a),
    do: %{completed_on: day, difficulty: d, complexity: c, expected: e, actual: a}
end
