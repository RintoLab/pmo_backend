defmodule RintoPMOWeb.V1.RequirementSchedulingControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Calendar
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Estimates, Lifecycle}
  alias RintoPMO.Tasks.Task

  @friday "2026-10-16"
  @monday "2026-10-19"
  @tuesday "2026-10-20"

  test "board and list agree on split allocation, move and removal without lifecycle writes",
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

    [fri, mon] = initial = board(conn, @friday, @monday) |> for_leaf(id)
    assert %{"day" => @friday, "minutes" => 20} = fri
    assert %{"day" => @monday, "minutes" => 45} = mon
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

  defp leaf(ctx, {o, l, p}, attrs \\ []) do
    # The context creates the leaf and its real lifecycle record; no Task fixture.
    project = insert(:project)

    assert {:ok, r} =
             RintoPMO.Requirements.create_requirement(
               project,
               Map.new([title: "Scheduled leaf"] ++ attrs),
               ctx.current_actor.id,
               :rest
             )

    assert {:ok, _} =
             Estimates.replace(r.id, %{
               "optimistic" => o,
               "likely" => l,
               "pessimistic" => p,
               "complexity" => 1,
               "difficulty" => 1
             })

    %{r | project: project}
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
