defmodule RintoPMO.RequirementSchedulingTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.{Calendar, Projects, Requirements}
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Scheduling, StatusEntry, Tracking}
  alias RintoPMO.Tasks.Task

  @friday ~D[2026-10-16]
  @monday ~D[2026-10-19]
  @tuesday ~D[2026-10-20]
  @wednesday ~D[2026-10-21]
  @thursday ~D[2026-10-22]
  @base ~U[2026-01-01 07:00:00.000000Z]

  setup do
    %{project: insert(:project), owner: insert(:human_profile)}
  end

  test "actual 200 and a new 10-minute estimate remain independent of each other and of scheduling",
       ctx do
    r = requirement(ctx, %{title: "Export"})
    [created] = Lifecycle.entries(r.id)
    retime(created.id, 0)
    step(ctx.owner, r, 1, :analyzing, 0)
    step(ctx.owner, r, 2, :waiting_execution, 200)
    log = Lifecycle.entries(r.id)
    baseline = Repo.reload!(r)
    events = Repo.aggregate(RintoPMO.EventBus.Receipt, :count)
    issues = Requirements.list_multica_issues(r)

    estimate!(r, 90, 90, 90)
    estimate!(r, 10, 10, 10)

    assert {:ok, %{effective_minutes: 200.0 = actual, estimate: %{expected: 10 = expected}}} =
             Tracking.summary(r.id)

    assert actual - expected == 190

    assert {:ok, %{added_count: 1}} = schedule(r)
    assert [%{day: @friday, minutes: 10}] = Scheduling.by_requirement(@friday, @monday)[r.id]

    estimate!(r, 15, 15, 15)
    assert [%{day: @friday, minutes: 15}] = Scheduling.by_requirement(@friday, @monday)[r.id]

    assert {:ok, %{effective_minutes: 200.0, estimate: %{expected: 15}}} = Tracking.summary(r.id)
    assert Lifecycle.entries(r.id) == log
    assert Repo.aggregate(RintoPMO.EventBus.Receipt, :count) == events
    assert Requirements.list_multica_issues(r) == issues
    assert Repo.reload!(r).status == baseline.status
    assert Repo.reload!(r).updated_at == baseline.updated_at
    refute Repo.exists?(Task)
  end

  test "65 minutes move as a whole across weeks, with identical narrow reads and repeat drags",
       ctx do
    {:ok, _} = Calendar.put_leave(@friday, Calendar.daily_capacity() - 20)
    r = requirement(ctx, %{title: "Cross-week"})
    estimate!(r, 30, 60, 120)
    id = r.id
    assert {:ok, %{added: [%{requirement_id: ^id, planned_start_on: @friday}]}} = schedule(r)

    expected = [%{requirement_id: id, day: @monday, minutes: 65}]

    assert Scheduling.by_requirement(@friday, @monday) == %{id => expected}
    assert Scheduling.by_requirement(@monday, @monday) == %{id => expected}

    assert {:ok, %{added: [], skipped: [%{requirement_id: ^id, reason: :already_scheduled}]}} =
             schedule(r, @monday)

    assert Scheduling.by_requirement(@friday, @monday) == %{id => expected}
    assert Repo.reload!(r).planned_start_on == @friday
    refute Repo.exists?(Task)
  end

  test "default date searches from the Shanghai business date and skips days without capacity",
       ctx do
    today = Calendar.planning_today()
    friday = Date.add(Calendar.monday_of(today), 4)
    next_monday = Calendar.next_week(today)

    unless Date.after?(today, friday) do
      for day <- Date.range(today, friday), do: Calendar.put_leave(day, 480)
    end

    r = requirement(ctx, %{title: "Default start"})
    estimate!(r, 1, 1, 1)

    assert {:ok, %{added_count: 1, planned_start_on: ^today}} = Scheduling.request(r.id, %{})

    assert [%{day: ^next_monday, minutes: 1}] =
             Scheduling.by_requirement(today, next_monday)[r.id]
  end

  test "the PMO day crosses midnight in Shanghai without shifting explicit dates" do
    assert Calendar.planning_today(~U[2026-10-19 15:59:59Z]) == @monday
    assert Calendar.planning_today(~U[2026-10-19 17:00:00Z]) == @tuesday
    assert Calendar.planning_today(~U[2026-10-18 17:00:00Z]) == @monday
  end

  test "short work leaves smaller gaps, and manual and priority changes do not displace others",
       ctx do
    {:ok, _} = Calendar.put_leave(@friday, 420)
    monday = estimated(ctx, "Existing Monday", 480)
    larger = estimated(ctx, "New work", 70)
    smaller = estimated(ctx, "Low priority", 50)
    assert {:ok, _} = Requirements.update_requirement(smaller, %{priority: 5})
    assert {:ok, %{added_count: 1}} = schedule(monday, @monday)
    assert {:ok, %{added_count: 1}} = schedule(larger)
    assert {:ok, %{added_count: 1}} = schedule(smaller)
    assert {:ok, _} = Requirements.update_requirement(larger, %{priority: 1})

    assert [{@monday, 480}] = slots(monday)
    assert [{@tuesday, 70}] = slots(larger)
    assert [{@friday, 50}] = slots(smaller)
  end

  test "a long leaf starts on a completely vacant day and cannot cross booked work", ctx do
    monday = estimated(ctx, "Full Monday", 480)
    assert {:ok, %{added_count: 1}} = schedule(monday, @monday)
    assert {:ok, 1} = Calendar.import_year(2026, "test", [{@wednesday, :holiday, "Holiday"}])

    long = estimated(ctx, "Ten hours", 600)
    assert {:ok, %{added_count: 1}} = schedule(long)

    assert [{@tuesday, 480}, {@thursday, 120}] = slots(long)
    assert [{@monday, 480}] = slots(monday)
  end

  test "completion frees its exact slot, while existing Monday work stays put", ctx do
    first = estimated(ctx, "Ahead of schedule", 480)
    second = estimated(ctx, "Committed on Monday", 70)
    assert {:ok, %{added_count: 1}} = schedule(first)
    assert {:ok, %{added_count: 1}} = schedule(second)
    assert [{@monday, 70}] = slots(second)

    for {phase, seq} <-
          Enum.with_index(
            [
              :analyzing,
              :waiting_execution,
              :executing,
              :waiting_acceptance,
              :accepting,
              :completed
            ],
            1
          ) do
      attrs = %{
        "command_id" => Ecto.UUID.generate(),
        "expected_sequence" => seq,
        "to_status" => to_string(phase)
      }

      attrs =
        if phase == :waiting_acceptance do
          Map.put(attrs, "review_evidence", %{
            "issue_id" => Ecto.UUID.generate(),
            "evidence" => "Passed acceptance"
          })
        else
          attrs
        end

      assert {:ok, _} = Lifecycle.transition(first.id, ctx.owner, :rest, attrs)
    end

    assert slots(first) == []
    assert [{@monday, 70}] = slots(second)
    third = estimated(ctx, "Explicit slot reuse", 60)
    assert {:ok, %{added_count: 1}} = schedule(third)
    assert [{@friday, 60}] = slots(third)
    assert [{@monday, 70}] = slots(second)
  end

  test "a failed booking or re-estimate leaves all existing commitments intact", ctx do
    r = estimated(ctx, "Committed", 70)
    too_long = estimated(ctx, "Does not fit", 2_147_483_647)
    assert {:ok, %{added_count: 1}} = schedule(r)

    assert {:ok, %{added: [], skipped: [%{reason: :no_capacity}]}} = schedule(too_long)
    assert Repo.reload!(too_long).planned_start_on == nil
    assert slots(too_long) == []

    assert {:error, :schedule_no_capacity} = Estimates.replace(r.id, estimate(2_147_483_647))
    assert Estimates.current(Repo.reload!(r)).expected == 70
    assert [{@friday, 70}] = slots(r)
  end

  test "calendar shrink reports excess without moving either plan; re-estimating changes one",
       ctx do
    a = estimated(ctx, "First", 380)
    b = estimated(ctx, "Second", 80)
    assert {:ok, %{added_count: 1}} = schedule(a)
    assert {:ok, %{added_count: 1}} = schedule(b)
    assert {:ok, _} = Calendar.put_leave(@friday, 100)

    assert [%{capacity: 380, allocated: 460, conflict_minutes: 80}] =
             Scheduling.plan(@friday, @friday)

    assert [{@friday, 380}] = slots(a)
    assert [{@friday, 80}] = slots(b)
    estimate!(a, 450, 450, 450)
    assert [{@monday, 450}] = slots(a)
    assert [{@friday, 80}] = slots(b)
  end

  test "parent expansion adds only eligible leaves and does not make closed branches into work",
       ctx do
    root = requirement(ctx, %{title: "Parent"})
    branch = requirement(ctx, %{title: "Middle", parent_id: root.id})
    a = requirement(ctx, %{title: "A", parent_id: branch.id})
    b = requirement(ctx, %{title: "B", parent_id: root.id})
    c = requirement(ctx, %{title: "C", parent_id: root.id})
    closed = insert(:requirement, project: ctx.project, parent_id: root.id, status: :completed)
    hidden = insert(:requirement, project: ctx.project, parent_id: closed.id)
    archived = insert(:requirement, project: ctx.project, parent_id: root.id)
    estimate!(archived, 90, 90, 90)

    insert(:requirement,
      project: ctx.project,
      parent_id: archived.id,
      archived_at: DateTime.utc_now()
    )

    estimate!(a, 0, 0, 0)
    estimate!(c, 20, 20, 20)
    estimate!(hidden, 99, 99, 99)
    assert {:ok, %{added_count: 1}} = schedule(c, @monday)
    assert {:error, :bad_request, %{id: _}} = Scheduling.request_leaf(root.id, date(@friday))

    assert {:ok, %{added: [%{requirement_id: id, planned_start_on: @friday}]} = result} =
             schedule(root)

    assert id == a.id
    assert result.added_count == 1
    assert result.skipped_count == 2

    assert Map.new(result.skipped, &{&1.requirement_id, &1.reason}) == %{
             b.id => :unestimated,
             c.id => :already_scheduled
           }

    assert {:ok, %{added_count: 0, skipped: [%{reason: :unestimated}]}} = schedule(b)
    estimate!(b, 5, 5, 5)
    assert Repo.reload!(c).planned_start_on == @monday

    assert Enum.all?(
             [root, branch, b, closed, hidden, archived],
             &is_nil(Repo.reload!(&1).planned_start_on)
           )

    assert [%{minutes: 0}] = Scheduling.by_requirement(@friday, @friday)[a.id]
    refute Repo.exists?(Task)
  end

  test "new children, closed ancestry and inactive projects no longer consume capacity", ctx do
    root = requirement(ctx, %{title: "Parent"})
    leaf = requirement(ctx, %{title: "Becomes parent", parent_id: root.id})
    estimate!(leaf, 50, 50, 50)
    assert {:ok, %{added_count: 1}} = schedule(leaf)
    child = requirement(ctx, %{title: "New child", parent_id: leaf.id})
    estimate!(child, 30, 30, 30)
    assert Scheduling.by_requirement(@friday, @monday) == %{}
    assert Repo.reload!(child).planned_start_on == nil
    assert {:ok, %{added_count: 1}} = schedule(child)

    step(ctx.owner, root, 1, :cancelled, 1)
    assert Scheduling.by_requirement(@friday, @monday) == %{}
    assert {:error, :bad_request, _} = schedule(child)

    independent = estimated(ctx, "Independent", 10)
    assert {:ok, %{added_count: 1}} = schedule(independent)
    assert {:ok, _} = Projects.archive_project(ctx.project)
    assert Scheduling.by_requirement(@friday, @monday) == %{}
    assert {:error, :bad_request, _} = schedule(independent)
  end

  defp estimated(ctx, title, minutes) do
    r = requirement(ctx, %{title: title})
    assert {:ok, _} = Estimates.replace(r.id, estimate(minutes))
    r
  end

  defp estimate(minutes) do
    %{
      "optimistic" => minutes,
      "likely" => minutes,
      "pessimistic" => minutes,
      "difficulty" => 3,
      "complexity" => 2
    }
  end

  defp slots(r) do
    Scheduling.by_requirement(@friday, @thursday)
    |> Map.get(r.id, [])
    |> Enum.map(&{&1.day, &1.minutes})
  end

  defp requirement(ctx, attrs) do
    {:ok, r} = Requirements.create_requirement(ctx.project, attrs, ctx.owner.id, :rest)
    r
  end

  defp estimate!(r, o, l, p) do
    assert {:ok, _} =
             Estimates.replace(r.id, %{
               "optimistic" => o,
               "likely" => l,
               "pessimistic" => p,
               "difficulty" => 3,
               "complexity" => 2
             })
  end

  defp step(actor, r, sequence, status, minute) do
    assert {:ok, entry} =
             Lifecycle.transition(r.id, actor, :rest, %{
               "command_id" => Ecto.UUID.generate(),
               "expected_sequence" => sequence,
               "to_status" => to_string(status)
             })

    retime(entry.id, minute)
  end

  defp retime(id, minute) do
    Repo.get!(StatusEntry, id)
    |> Ecto.Changeset.change(occurred_at: DateTime.add(@base, minute, :minute))
    |> Repo.update!()
  end

  defp schedule(r, day \\ @friday), do: Scheduling.request(r.id, date(day))
  defp date(day), do: %{"planned_start_on" => Date.to_iso8601(day)}
end
