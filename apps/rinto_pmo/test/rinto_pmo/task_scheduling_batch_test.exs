defmodule RintoPMO.TaskSchedulingBatchTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Tasks
  alias RintoPMO.Tasks.Dependency

  @day ~D[2026-10-14]

  setup do
    root = insert(:requirement)
    %{root: root}
  end

  test "schedules only selected requirements’ backlog tasks, preserving existing plans and history",
       %{
         root: root
       } do
    branch = insert(:requirement, parent_id: root.id)
    leaf = insert(:requirement, parent_id: branch.id, priority: 1)
    sibling = insert(:requirement, parent_id: root.id)
    first = insert(:task, requirement: leaf)

    second =
      insert(:task,
        requirement: sibling,
        status: :in_progress,
        first_planned_on: ~D[2026-10-01]
      )

    scheduled =
      insert(:task,
        requirement: sibling,
        planned_start_on: ~D[2026-10-20],
        first_planned_on: ~D[2026-10-10]
      )

    done = insert(:task, requirement: leaf, status: :done)
    cancelled = insert(:task, requirement: leaf, status: :cancelled)
    unrelated = insert(:task)
    other_project = insert(:task)

    ids = [leaf.id, sibling.id]
    assert {:ok, result} = schedule(ids)
    assert Enum.map(result.tasks, & &1.id) == Enum.sort([first.id, second.id])
    assert Enum.all?(result.tasks, &(&1.planned_start_on == @day))
    assert Enum.find(result.tasks, &(&1.id == first.id)).priority == 1
    assert Enum.find(result.tasks, &(&1.id == first.id)).estimate_likely == nil
    assert Repo.reload!(first).first_planned_on == @day
    assert Repo.reload!(second).first_planned_on == ~D[2026-10-01]

    assert Map.new(result.skipped, &{&1.task_id, &1.reason}) == %{
             scheduled.id => :already_scheduled,
             done.id => :not_live,
             cancelled.id => :not_live
           }

    for unchanged <- [scheduled, done, cancelled, unrelated, other_project] do
      actual = Repo.reload!(unchanged)
      assert actual.planned_start_on == unchanged.planned_start_on
      assert actual.first_planned_on == unchanged.first_planned_on
      assert actual.updated_at == unchanged.updated_at
    end

    assert {:ok, %{tasks: [], skipped: skipped}} = schedule(ids, "2026-10-21")
    assert length(skipped) == 5
    assert Repo.reload!(first).planned_start_on == @day
  end

  test "validates internal dependencies against the final batch regardless of task order", %{
    root: root
  } do
    waiting = insert(:task, requirement: root)
    middle = insert(:task, requirement: root)
    prerequisite = insert(:task, requirement: root)
    assert {:ok, _} = Tasks.add_dependency(waiting, middle.id)
    assert {:ok, _} = Tasks.add_dependency(middle, prerequisite.id)

    assert {:ok, %{tasks: tasks}} = schedule(root.id)
    assert length(tasks) == 3
    assert Enum.all?(tasks, &(&1.planned_start_on == @day))
  end

  test "external unscheduled or later prerequisites roll back the entire batch", %{
    root: root
  } do
    independent = insert(:task, requirement: root)
    waiting = insert(:task, requirement: root)
    external = insert(:task)
    assert {:ok, _} = Tasks.add_dependency(waiting, external.id)

    for day <- [nil, Date.add(@day, 1)] do
      external |> Ecto.Changeset.change(planned_start_on: day) |> Repo.update!()
      assert {:error, :dependency_out_of_order, details} = schedule(root.id)
      assert details.task_id == waiting.id
      assert details.depends_on_id == external.id
      assert details.depends_on_planned_start_on == day

      for task <- [independent, waiting] do
        actual = Repo.reload!(task)
        assert actual.planned_start_on == nil
        assert actual.first_planned_on == nil
        assert actual.updated_at == task.updated_at
      end

      assert Repo.reload!(external).planned_start_on == day
    end
  end

  test "keeps scheduled tasks even within the requirement and checks their constraints", %{
    root: root
  } do
    prerequisite =
      insert(:task, requirement: root, planned_start_on: Date.add(@day, 1))

    waiting = insert(:task, requirement: root)
    assert {:ok, _} = Tasks.add_dependency(waiting, prerequisite.id)
    assert {:error, :dependency_out_of_order, _} = schedule(root.id)
    assert Repo.reload!(waiting).planned_start_on == nil
    assert Repo.reload!(prerequisite).planned_start_on == Date.add(@day, 1)
  end

  test "checks downstream tasks outside the batch without moving them", %{
    root: root
  } do
    prerequisite = insert(:task, requirement: root)
    waiting = insert(:task, planned_start_on: Date.add(@day, -1))
    # A previously completed prerequisite can have been reopened into the backlog.
    %{task_id: waiting.id, depends_on_id: prerequisite.id}
    |> Dependency.changeset()
    |> Repo.insert!()

    assert {:error, :dependency_out_of_order, details} = schedule(root.id)
    assert details.task_id == waiting.id
    assert Repo.reload!(prerequisite).planned_start_on == nil
    assert Repo.reload!(waiting).planned_start_on == Date.add(@day, -1)
  end

  test "accepts earlier, same-day and terminal external prerequisites", %{
    root: root
  } do
    waiting = insert(:task, requirement: root)

    for attrs <- [
          [planned_start_on: Date.add(@day, -1)],
          [planned_start_on: @day],
          [status: :done],
          [status: :cancelled]
        ] do
      prerequisite = insert(:task, attrs)
      assert {:ok, _} = Tasks.add_dependency(waiting, prerequisite.id)
    end

    assert {:ok, %{tasks: [_]}} = schedule(root.id)
  end

  defp schedule(ids, day \\ Date.to_iso8601(@day)),
    do: Tasks.schedule_unplanned_tasks(List.wrap(ids), Date.from_iso8601!(day))
end
