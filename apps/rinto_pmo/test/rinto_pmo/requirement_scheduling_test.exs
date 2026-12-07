defmodule RintoPMO.RequirementSchedulingTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Calendar
  alias RintoPMO.Requirements
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Scheduling, StatusEntry, Tracking}
  alias RintoPMO.Tasks.Task

  @friday ~D[2026-10-16]
  @monday ~D[2026-10-19]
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

  test "65 minutes split 20 + 45 across weeks, with identical narrow reads and repeat drags",
       ctx do
    {:ok, _} = Calendar.put_leave(@friday, Calendar.daily_capacity() - 20)
    r = requirement(ctx, %{title: "Cross-week"})
    estimate!(r, 30, 60, 120)
    id = r.id
    assert {:ok, %{added: [%{requirement_id: ^id, planned_start_on: @friday}]}} = schedule(r)

    expected = [
      %{requirement_id: id, day: @friday, minutes: 20},
      %{requirement_id: id, day: @monday, minutes: 45}
    ]

    assert Scheduling.by_requirement(@friday, @monday) == %{id => expected}
    assert Scheduling.by_requirement(@monday, @monday) == %{id => [List.last(expected)]}

    assert {:ok, %{added: [], skipped: [%{requirement_id: ^id, reason: :already_scheduled}]}} =
             schedule(r, @monday)

    assert Scheduling.by_requirement(@friday, @monday) == %{id => expected}
    assert Repo.reload!(r).planned_start_on == @friday
    refute Repo.exists?(Task)
  end

  test "default date starts on the closest calendar day with capacity", ctx do
    today = Date.utc_today()
    friday = Date.add(Calendar.monday_of(today), 4)
    next_monday = Calendar.next_week(today)

    unless Date.after?(today, friday) do
      for day <- Date.range(today, friday), do: Calendar.put_leave(day, 480)
    end

    r = requirement(ctx, %{title: "Default start"})
    estimate!(r, 1, 1, 1)

    assert {:ok, %{added_count: 1, planned_start_on: ^next_monday}} =
             Scheduling.request(r.id, %{})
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

    Repo.update!(Ecto.Changeset.change(root, status: :completed))
    assert Scheduling.by_requirement(@friday, @monday) == %{}
    assert {:error, :bad_request, _} = schedule(child)
    Repo.update!(Ecto.Changeset.change(root, status: :waiting_analysis))
    Repo.update!(Ecto.Changeset.change(ctx.project, status: :archived))
    assert Scheduling.by_requirement(@friday, @monday) == %{}
    assert {:error, :bad_request, _} = schedule(root)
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
