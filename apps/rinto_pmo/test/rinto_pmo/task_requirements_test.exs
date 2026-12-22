defmodule RintoPMO.TaskRequirementsTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Calendar
  alias RintoPMO.Requirements
  alias RintoPMO.Schedule
  alias RintoPMO.Tasks
  alias RintoPMO.Tasks.Task

  test "legacy task start and completion never infer a requirement status" do
    for status <- [:backlog, :todo] do
      parent = insert(:requirement, status: status)
      requirement = insert(:requirement, parent: parent, status: status)
      actor = insert(:actor)
      task = insert(:task, requirement: requirement, assignee: actor)

      assert {:error, :task_not_yours} =
               normalize_error(Tasks.transition_task(task, :start, insert(:actor).id))

      assert Requirements.get_requirement!(requirement.id).status == status
      assert {:ok, started} = Tasks.transition_task(task, :start, actor.id)
      assert Requirements.get_requirement!(requirement.id).status == status
      assert Requirements.get_requirement!(parent.id).status == status
      assert {:ok, _done} = Tasks.transition_task(started, :complete, actor.id)
      assert Requirements.get_requirement!(requirement.id).status == status
      assert Requirements.Lifecycle.entries(requirement.id) == []
    end
  end

  test "starting preserves in_progress, closed or archived statuses without blocking the task" do
    actor = insert(:actor)

    for attrs <- [
          %{status: :in_progress},
          %{status: :done},
          %{status: :cancelled, archived_at: DateTime.utc_now()},
          %{status: :done, archived_at: DateTime.utc_now()}
        ] do
      requirement = insert(:requirement, attrs)
      task = insert(:task, requirement: requirement, assignee: actor)
      assert {:ok, %{status: :in_progress}} = Tasks.transition_task(task, :start, actor.id)
      assert Requirements.get_requirement!(requirement.id).status == requirement.status
    end
  end

  defp normalize_error({:error, code, _details}), do: {:error, code}

  test "creation requires an open leaf requirement" do
    parent = insert(:requirement)
    insert(:requirement, parent: parent)

    invalid = [
      nil,
      UUIDv7.generate(),
      parent.id,
      insert(:requirement, status: :done).id,
      insert(:requirement, status: :cancelled).id,
      insert(:requirement, archived_at: DateTime.utc_now()).id
    ]

    for id <- invalid do
      assert {:error, chset} =
               Tasks.create_task(%{
                 title: "Work",
                 requirement_id: id
               })

      assert errors_on(chset).requirement_id
    end

    requirement = insert(:requirement, priority: 2, status: :todo)

    assert {:ok, task} =
             Tasks.create_task(%{
               title: "Work",
               requirement_id: requirement.id
             })

    assert Requirements.get_requirement!(requirement.id).status == :todo
    assert task.requirement_id == requirement.id
    assert task.priority == 2
    refute :priority in Task.__schema__(:fields)
  end

  test "priority changes affect existing tasks, filters, dependency reads and mutation responses" do
    requirement = insert(:requirement, priority: 4)
    task = insert(:task, requirement: requirement)
    other = insert(:task, requirement: requirement)
    assert {:ok, _edge} = Tasks.add_dependency(other, task.id)

    assert {:ok, _requirement} = RintoPMO.Factory.update_requirement(requirement, %{priority: 1})
    assert Tasks.get_task!(task.id).priority == 1
    assert length(Tasks.list_tasks(%{priority: 1})) == 2
    assert Tasks.list_tasks(%{priority: 4}) == []
    assert [%{priority: 1}] = Tasks.list_dependencies(other)
    assert [%{priority: 1}] = Tasks.list_dependents(task)
    assert {:ok, %{priority: 1}} = Tasks.update_task(task, %{title: "Updated using stale struct"})
    actor = insert(:multica_agent)
    assert {:ok, %{priority: 1} = claimed} = Tasks.claim_task(task, actor.id)
    assert {:ok, %{priority: 1}} = Tasks.transition_task(claimed, :start, actor.id)
    assert [%{task: %{priority: 1}}] = Schedule.history(Date.utc_today(), Date.utc_today())

    assert {:error, chset} = Tasks.update_task(task, %{priority: 5})
    assert errors_on(chset).priority == ["is inherited from the requirement"]
  end

  test "schedule repacks when requirement priority changes" do
    week = Calendar.next_week(Calendar.current_week())

    first =
      insert(:task,
        priority: 2,
        planned_start_on: week,
        estimate_optimistic: 60,
        estimate_likely: 60,
        estimate_pessimistic: 60
      )

    second =
      insert(:task,
        priority: 4,
        planned_start_on: week,
        estimate_optimistic: 60,
        estimate_likely: 60,
        estimate_pessimistic: 60
      )

    assert [plan] = Schedule.pack(week, week)
    assert Enum.map(plan.allocations, & &1.task.id) == [first.id, second.id]
    requirement = Requirements.get_requirement!(second.requirement_id)
    assert {:ok, _} = RintoPMO.Factory.update_requirement(requirement, %{priority: 1})
    assert [plan] = Schedule.pack(week, week)
    assert Enum.map(plan.allocations, & &1.task.id) == [second.id, first.id]
  end

  test "a legacy task does not block breaking a requirement down into results" do
    task = insert(:task)

    assert {:ok, child} =
             RintoPMO.Factory.create_requirement_fixture(%{
               title: "Child",
               parent_id: task.requirement_id
             })

    assert child.parent_id == task.requirement_id
    assert Tasks.get_task!(task.id).requirement_id == task.requirement_id
  end

  test "open requirements can change priority and edit their title" do
    assert {:ok, draft} = RintoPMO.Factory.create_requirement_fixture(%{title: "Default"})
    assert draft.priority == 3

    for status <- [:todo, :in_progress] do
      requirement = insert(:requirement, status: status)
      assert {:ok, updated} = RintoPMO.Factory.update_requirement(requirement, %{priority: 1})
      assert updated.priority == 1

      assert {:ok, changed} =
               RintoPMO.Factory.update_requirement(requirement, %{title: "Changed"})

      assert changed.title == "Changed"
      assert changed.status_sequence == requirement.status_sequence
      assert changed.status == status

      for priority <- [nil, 0, 6] do
        assert {:error, chset} =
                 RintoPMO.Factory.update_requirement(requirement, %{priority: priority})

        assert errors_on(chset).priority
      end
    end
  end
end
