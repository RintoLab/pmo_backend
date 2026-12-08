defmodule RintoPMOWeb.V1.ManualPlanningTest do
  use RintoPMOWeb.ConnCase, async: true
  use Oban.Testing, repo: RintoPMO.Repo

  alias RintoPMO.EventBus.ProcessEvent
  alias RintoPMO.Tasks
  alias RintoPMO.TasksMock

  @estimate %{"optimistic" => 15, "likely" => 30, "pessimistic" => 45}

  setup do
    requirement = insert(:requirement)
    task = insert(:task, requirement: requirement)

    stub(TasksMock, :get_task!, &Tasks.get_task!/1)
    stub(TasksMock, :update_task, &Tasks.update_task/2)

    {:ok, task: task, requirement: requirement}
  end

  test "keeps manual writes, independent nulls, and requirement-derived priority", ctx do
    conn = ctx.conn
    req_path = ~p"/api/v1/requirements/#{ctx.requirement.id}"
    task_path = ~p"/api/v1/tasks/#{ctx.task.id}"

    assert %{"priority" => 2} = conn |> patch(req_path, %{"priority" => 2}) |> read(200)
    assert %{"priority" => 2} = conn |> get(req_path) |> read(200)
    assert [%{worker: worker} = event_job] = all_enqueued()
    assert worker == inspect(ProcessEvent)

    assert %{"difficulty" => 5, "estimate" => @estimate, "priority" => 2} =
             conn |> patch(task_path, %{"difficulty" => 5, "estimate" => @estimate}) |> read(200)

    assert %{"difficulty" => 5, "estimate" => @estimate, "priority" => 2} =
             conn |> get(task_path) |> read(200)

    assert %{"difficulty" => 8, "estimate" => @estimate} =
             conn |> patch(task_path, %{"difficulty" => 8}) |> read(200)

    assert %{"difficulty" => 8, "estimate" => nil} =
             conn |> patch(task_path, %{"estimate" => nil}) |> read(200)

    assert %{"difficulty" => 8, "estimate" => @estimate} =
             conn |> patch(task_path, %{"estimate" => @estimate}) |> read(200)

    assert %{"difficulty" => nil, "estimate" => @estimate} =
             conn |> patch(task_path, %{"difficulty" => nil}) |> read(200)

    assert %{"difficulty" => nil, "estimate" => @estimate, "priority" => 2} =
             conn |> get(task_path) |> read(200)

    # Task planning enqueues no extra work beyond the requirement change event.
    assert all_enqueued() == [event_job]
  end

  test "invalid input cannot change planning values or enqueue a job", ctx do
    conn = ctx.conn
    req_path = ~p"/api/v1/requirements/#{ctx.requirement.id}"
    task_path = ~p"/api/v1/tasks/#{ctx.task.id}"

    assert %{"priority" => 2} = conn |> patch(req_path, %{"priority" => 2}) |> read(200)
    assert [%{worker: worker} = event_job] = all_enqueued()
    assert worker == inspect(ProcessEvent)

    assert %{"difficulty" => 5} =
             conn |> patch(task_path, %{"difficulty" => 5, "estimate" => @estimate}) |> read(200)

    assert %{"error" => "validation_error", "details" => %{"priority" => [_ | _]}} =
             conn |> patch(req_path, %{"priority" => 6}) |> json_response(422)

    assert %{"error" => "invalid_difficulty"} =
             conn
             |> patch(task_path, %{"difficulty" => 4, "estimate" => nil})
             |> json_response(422)

    assert %{"error" => "invalid_estimate", "details" => %{"field" => "pessimistic"}} =
             conn
             |> patch(task_path, %{"difficulty" => 8, "estimate" => %{@estimate | "likely" => 99}})
             |> json_response(422)

    assert %{"priority" => 2} = conn |> get(req_path) |> read(200)

    assert %{"difficulty" => 5, "estimate" => @estimate, "priority" => 2} =
             conn |> get(task_path) |> read(200)

    assert all_enqueued() == [event_job]
  end

  test "the retired HTTP triggers are not routed" do
    for {verb, path} <- [
          {"POST", "/api/v1/tasks/id/estimate"},
          {"POST", "/api/v1/requirements/estimate"},
          {"POST", "/api/v1/requirements/id/prioritize"},
          {"POST", "/api/v1/conversations/id/close"},
          {"GET", "/api/v1/ai_roles"},
          {"GET", "/api/v1/ai_models"},
          {"GET", "/api/v1/ai_auth/openai_codex"}
        ] do
      assert Phoenix.Router.route_info(RintoPMOWeb.Router, verb, path, "localhost") == :error
    end
  end

  defp read(conn, status), do: conn |> json_response(status) |> Map.fetch!("data")
end
