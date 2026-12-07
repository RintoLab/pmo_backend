defmodule RintoPMOWeb.V1.RequirementSchedulingControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Calendar
  alias RintoPMO.{Repo, Requirements}
  alias RintoPMO.Requirements.{Estimates, Lifecycle, Tree}
  alias RintoPMO.Tasks.Task

  @friday "2026-10-16"
  @monday "2026-10-19"
  @tuesday "2026-10-20"

  test "board and list agree on whole-slot allocation, move and removal without lifecycle writes",
       ctx do
    conn = ctx.conn
    {:ok, _} = Calendar.put_leave(Date.from_iso8601!(@friday), 460)
    r = leaf(ctx, {30, 60, 120})
    other = leaf(ctx, {60, 60, 60})
    id = r.id
    path = ~p"/api/v1/requirements/#{id}/schedule"
    before = Repo.reload!(r)
    log = Lifecycle.entries(id)
    assert %{status: :waiting_analysis} = before

    assert %{"data" => %{"added" => [%{"requirement_id" => ^id}], "added_count" => 1}} =
             conn |> post(path, %{planned_start_on: @friday}) |> json_response(200)

    conn
    |> post(~p"/api/v1/requirements/#{other.id}/schedule", %{planned_start_on: @tuesday})
    |> json_response(200)

    [mon] = initial = board(conn, @friday, @monday) |> for_leaf(id)
    assert %{"day" => @monday, "minutes" => 65} = mon
    assert [%{"id" => ^id, "allocations" => ^initial}] = list(conn, @friday, @monday)
    assert [%{"id" => ^id, "allocations" => [^mon]}] = list(conn, @monday, @monday)

    assert %{"data" => %{"requirement_id" => ^id, "planned_start_on" => @tuesday}} =
             conn |> patch(path, %{planned_start_on: @tuesday}) |> json_response(200)

    assert list(conn, @friday, @monday) == []

    assert [%{"day" => @tuesday, "minutes" => 65}] =
             moved = board(conn, @tuesday, @tuesday) |> for_leaf(id)

    assert row = Enum.find(list(conn, @tuesday, @tuesday), &(&1["id"] == id))
    assert row["allocations"] == moved

    assert response(delete(conn, path), 204) == ""
    assert response(delete(conn, path), 204) == ""
    assert board(conn, @friday, @monday) |> for_leaf(id) == []
    refute Enum.any?(list(conn, @tuesday, @tuesday), &(&1["id"] == id))

    assert %{"data" => rows} = conn |> get(~p"/api/v1/requirements") |> json_response(200)
    assert %{"planned_start_on" => nil} = Enum.find(rows, &(&1["id"] == id))
    assert Repo.reload!(other).planned_start_on == Date.from_iso8601!(@tuesday)
    assert Repo.reload!(r) == before
    assert Lifecycle.entries(id) == log
    refute Repo.exists?(Task)
  end

  test "cancelling a parent clears its subtree but keeps a sibling's date and child histories",
       ctx do
    conn = ctx.conn
    project = insert(:project)
    grandparent = create_requirement(ctx, project)
    parent = create_requirement(ctx, project, %{parent_id: grandparent.id})
    branch = create_requirement(ctx, project, %{parent_id: parent.id})
    first = create_requirement(ctx, project, %{parent_id: branch.id})
    second = create_requirement(ctx, project, %{parent_id: parent.id})
    sibling = create_requirement(ctx, project, %{parent_id: grandparent.id})

    for r <- [first, second, sibling], do: estimate(r, {10, 10, 10})

    assert %{"data" => %{"added_count" => 3}} =
             conn
             |> post(~p"/api/v1/requirements/#{grandparent.id}/schedule", %{
               planned_start_on: @friday
             })
             |> json_response(200)

    snapshots = for r <- [branch, first, second, sibling], do: snapshot(r)
    sibling_id = sibling.id

    assert %{"data" => %{"to_status" => "cancelled"}} =
             conn |> transition(parent, "cancelled", 1) |> json_response(200)

    assert Enum.all?([branch, first, second], &is_nil(Repo.reload!(&1).planned_start_on))
    assert Repo.reload!(sibling).planned_start_on == Date.from_iso8601!(@friday)
    assert Enum.map([branch, first, second, sibling], &snapshot/1) == snapshots

    assert [%{"requirement_id" => ^sibling_id, "minutes" => 10}] =
             board(conn, @friday, @monday)

    assert [%{"id" => ^sibling_id}] = list(conn, @friday, @monday)
    refute Repo.exists?(Task)
  end

  test "a completed and reopened subtree stays in Backlog until explicitly scheduled again",
       ctx do
    conn = ctx.conn
    project = insert(:project)
    parent = create_requirement(ctx, project)
    child = create_requirement(ctx, project, %{parent_id: parent.id})
    estimate(child, {10, 10, 10})
    child_id = child.id
    path = ~p"/api/v1/requirements/#{child_id}/schedule"

    assert %{"data" => %{"added_count" => 1}} =
             conn |> post(path, %{planned_start_on: @friday}) |> json_response(200)

    advance_to_accepting(conn, parent)

    assert %{"error" => "requirement_open_descendants"} =
             conn |> transition(parent, "completed", 6) |> json_response(409)

    assert Repo.reload!(child).planned_start_on == Date.from_iso8601!(@friday)

    advance_to_accepting(conn, child)
    close = transition_attrs("completed", 6)
    close_path = ~p"/api/v1/requirements/#{child_id}/transitions"
    assert conn |> post(close_path, close) |> json_response(200)
    assert Repo.reload!(child).planned_start_on == nil
    assert conn |> transition(parent, "completed", 6) |> json_response(200)
    assert conn |> transition(parent, "waiting_execution", 7) |> json_response(200)
    assert conn |> transition(child, "waiting_execution", 7) |> json_response(200)

    assert board(conn, @friday, @monday) == []
    assert list(conn, @friday, @monday) == []

    assert %{"data" => rows} =
             conn |> get(~p"/api/v1/requirements", parent_id: "all") |> json_response(200)

    assert %{"planned_start_on" => nil, "tracking" => %{"estimate" => %{"expected" => 10}}} =
             Enum.find(rows, &(&1["id"] == child_id))

    assert %{"data" => %{"added_count" => 1}} =
             conn |> post(path, %{planned_start_on: @monday}) |> json_response(200)

    # Replay returns the old receipt; it is not another close or clear.
    assert conn |> post(close_path, close) |> json_response(200)
    assert Repo.reload!(child).planned_start_on == Date.from_iso8601!(@monday)
    assert [%{"id" => ^child_id}] = list(conn, @monday, @monday)
    assert List.last(Lifecycle.entries(child_id)).to_status == :waiting_execution
    refute Repo.exists?(Task)
  end

  test "project and other filters run after global allocation and before pagination", ctx do
    {:ok, _} = Calendar.put_leave(Date.from_iso8601!(@friday), 460)
    high = leaf(ctx, {20, 20, 20}, priority: 1)
    low = leaf(ctx, {45, 45, 45}, priority: 2)
    low_id = low.id
    conn = ctx.conn

    for r <- [low, high] do
      conn
      |> post(~p"/api/v1/requirements/#{r.id}/schedule", %{planned_start_on: @friday})
      |> json_response(200)
    end

    path = ~p"/api/v1/projects/#{low.project.slug}/requirements"
    query = [parent_id: "all", limit: 1, scheduled_from: @friday, scheduled_to: @friday]
    assert %{"data" => []} = conn |> get(path, query) |> json_response(200)

    query = Keyword.merge(query, scheduled_to: @monday, priority: 2)

    assert %{"data" => [%{"id" => ^low_id, "allocations" => [allocation]}]} =
             conn |> get(path, query) |> json_response(200)

    assert %{"day" => @monday, "minutes" => 45} = allocation
    assert [^allocation] = board(conn, @friday, @monday) |> for_leaf(low_id)
  end

  test "unauthorized, missing, invalid and non-leaf writes cannot alter intents", ctx do
    r = leaf(ctx, {10, 10, 10})
    conn = ctx.conn
    path = ~p"/api/v1/requirements/#{r.id}/schedule"

    assert build_conn() |> post(path, %{}) |> json_response(401)
    assert conn |> patch(path, %{planned_start_on: @friday}) |> json_response(400)

    for input <- [
          %{planned_start_on: nil},
          %{planned_start_on: "2026-02-30"},
          %{planned_start_on: 123},
          %{planned_start_on: %{}},
          %{planned_start_on: [@friday]},
          %{planned_start_on: @friday, task_ids: []}
        ] do
      assert %{"details" => %{"planned_start_on" => [_]}} =
               conn |> post(path, input) |> json_response(400)
    end

    for {id, status} <- [{"invalid", 400}, {UUIDv7.generate(), 404}] do
      assert conn |> post(~p"/api/v1/requirements/#{id}/schedule", %{}) |> json_response(status)
    end

    assert Repo.reload!(r).planned_start_on == nil
    assert conn |> post(path, %{planned_start_on: @friday}) |> json_response(200)
    assert build_conn() |> patch(path, %{planned_start_on: @monday}) |> json_response(401)
    assert build_conn() |> delete(path) |> json_response(401)
    assert Repo.reload!(r).planned_start_on == Date.from_iso8601!(@friday)

    parent = insert(:requirement)
    _child = insert(:requirement, project: parent.project, parent_id: parent.id)
    parent_path = ~p"/api/v1/requirements/#{parent.id}/schedule"
    assert conn |> patch(parent_path, %{planned_start_on: @monday}) |> json_response(400)
    assert conn |> delete(parent_path) |> json_response(400)
  end

  test "exposes the Shanghai date and leaves existing allocations visible when over capacity",
       ctx do
    r = leaf(ctx, {70, 70, 70})
    conn = ctx.conn
    today = Calendar.planning_today()
    path = ~p"/api/v1/requirements/#{r.id}/schedule"

    assert %{"data" => %{"added_count" => 1}} =
             conn |> post(path, %{planned_start_on: @monday}) |> json_response(200)

    assert {:ok, _} = Calendar.put_leave(Date.from_iso8601!(@monday), 450)

    assert %{"today" => day, "data" => [%{"days" => days, "conflict_minutes" => 40}]} =
             conn |> get(~p"/api/v1/requirement-schedule", from: @monday) |> json_response(200)

    assert day == Date.to_iso8601(today)

    assert %{"day" => @monday, "capacity" => 30, "allocated" => 70, "conflict_minutes" => 40} =
             hd(days)

    assert %{"data" => [%{"week" => week}]} =
             conn |> get(~p"/api/v1/requirement-schedule") |> json_response(200)

    assert week == today |> Calendar.monday_of() |> Date.to_iso8601()

    assert [%{"allocations" => [%{"day" => @monday, "minutes" => 70}]}] =
             list(conn, @monday, @monday)
  end

  test "reads a requested number of whole business weeks in one response", %{conn: conn} do
    path = ~p"/api/v1/requirement-schedule"

    assert %{"today" => today, "data" => weeks} =
             conn |> get(path, weeks: 4) |> json_response(200)

    monday = today |> Date.from_iso8601!() |> Calendar.monday_of()

    assert Enum.map(weeks, & &1["week"]) ==
             Enum.map(0..3, &Date.to_iso8601(Date.add(monday, &1 * 7)))

    assert Enum.map(Enum.flat_map(weeks, & &1["days"]), & &1["day"]) ==
             Enum.map(0..27, &Date.to_iso8601(Date.add(monday, &1)))

    for query <- [
          [weeks: 0],
          [weeks: 53],
          [weeks: "4x"],
          [weeks: ["4"]],
          [weeks: 4, from: @friday],
          [weeks: 4, to: @monday]
        ] do
      assert %{"details" => %{"weeks" => [_]}} = conn |> get(path, query) |> json_response(400)
    end
  end

  test "no whole slot returns a reason and a failed move preserves the old plan", ctx do
    r = leaf(ctx, {600, 600, 600})
    id = r.id
    path = ~p"/api/v1/requirements/#{id}/schedule"
    outside = %{planned_start_on: "9999-12-31"}
    conn = ctx.conn

    assert %{
             "data" => %{
               "added" => [],
               "skipped" => [%{"requirement_id" => ^id, "reason" => "no_capacity"}]
             }
           } =
             conn |> post(path, outside) |> json_response(200)

    assert Repo.reload!(r).planned_start_on == nil
    assert conn |> post(path, %{planned_start_on: @monday}) |> json_response(200)

    assert %{"error" => "schedule_no_capacity"} =
             conn |> patch(path, outside) |> json_response(422)

    assert Repo.reload!(r).planned_start_on == Date.from_iso8601!(@monday)

    assert [
             %{"requirement_id" => ^id, "day" => @monday, "minutes" => 480},
             %{"requirement_id" => ^id, "day" => @tuesday, "minutes" => 120}
           ] = board(conn, @monday, @tuesday)
  end

  test "rejects bad read windows instead of falling back to backlog or the default week", %{
    conn: conn
  } do
    assert conn |> get(~p"/api/v1/requirements", scheduled_from: @friday) |> json_response(400)

    assert conn
           |> get(~p"/api/v1/requirements", scheduled_from: @monday, scheduled_to: @friday)
           |> json_response(400)

    assert conn |> get(~p"/api/v1/requirement-schedule", from: [@friday]) |> json_response(400)

    assert conn
           |> get(~p"/api/v1/requirement-schedule", from: @friday, to: "2028-01-01")
           |> json_response(400)
  end

  defp advance_to_accepting(conn, r) do
    for {phase, sequence} <-
          Enum.with_index(
            ~w(analyzing waiting_execution executing waiting_acceptance accepting),
            1
          ) do
      assert conn |> transition(r, phase, sequence) |> json_response(200)
    end
  end

  defp transition(conn, r, status, sequence) do
    attrs = transition_attrs(status, sequence)

    attrs =
      if status == "waiting_acceptance" and Tree.leaf?(r.id) do
        Map.put(attrs, :review_evidence, %{issue_id: Ecto.UUID.generate(), evidence: "Verified"})
      else
        attrs
      end

    post(conn, ~p"/api/v1/requirements/#{r.id}/transitions", attrs)
  end

  defp transition_attrs(status, sequence) do
    %{command_id: Ecto.UUID.generate(), expected_sequence: sequence, to_status: status}
  end

  defp snapshot(r) do
    {
      r.id,
      Repo.reload!(r) |> Map.drop([:planned_start_on]),
      Lifecycle.entries(r.id)
    }
  end

  defp create_requirement(ctx, project, attrs \\ %{}) do
    assert {:ok, r} =
             Requirements.create_requirement(
               project,
               Map.put_new(attrs, :title, "Scheduled requirement"),
               ctx.current_actor.id,
               :rest
             )

    %{r | project: project}
  end

  defp leaf(ctx, minutes, attrs \\ []) do
    r = create_requirement(ctx, insert(:project), Map.new(attrs))
    estimate(r, minutes)
    r
  end

  defp estimate(r, {o, l, p}) do
    assert {:ok, _} =
             Estimates.replace(r.id, %{
               "optimistic" => o,
               "likely" => l,
               "pessimistic" => p,
               "complexity" => 1,
               "difficulty" => 1
             })
  end

  defp board(conn, from, to) do
    %{"data" => weeks} =
      conn |> get(~p"/api/v1/requirement-schedule", from: from, to: to) |> json_response(200)

    Enum.flat_map(weeks, fn week ->
      days = week["days"]
      assert length(days) == 7
      assert week["capacity"] == Enum.sum_by(days, & &1["capacity"])
      assert week["allocated"] == Enum.sum_by(days, & &1["allocated"])
      Enum.flat_map(days, & &1["allocations"])
    end)
  end

  defp for_leaf(allocations, id), do: Enum.filter(allocations, &(&1["requirement_id"] == id))

  defp list(conn, from, to) do
    %{"data" => requirements} =
      conn
      |> get(~p"/api/v1/requirements", parent_id: "all", scheduled_from: from, scheduled_to: to)
      |> json_response(200)

    requirements
  end
end
