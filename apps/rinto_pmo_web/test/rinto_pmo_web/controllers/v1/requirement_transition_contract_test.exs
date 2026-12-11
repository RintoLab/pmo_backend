defmodule RintoPMOWeb.V1.RequirementTransitionContractTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Repo
  alias RintoPMO.Requirements.StatusEntry

  test "REST returns the original receipt after later changes and validates input before replay",
       %{conn: conn} do
    assert %{"data" => %{"id" => id, "status" => "backlog", "status_sequence" => 1}} =
             conn
             |> post(~p"/api/v1/requirements", %{title: "RINTO-266 synthetic receipt"})
             |> json_response(201)

    path = ~p"/api/v1/requirements/#{id}/transitions"
    log = ~p"/api/v1/requirements/#{id}/status-log"

    assert %{"data" => %{"effective_minutes" => +0.0, "entries" => [first]}} =
             conn |> get(log) |> json_response(200)

    assert %{"sequence" => 1, "from_status" => nil, "reported_minutes" => nil, "source" => "rest"} =
             first

    refute Map.has_key?(first, "review_evidence")

    assert %{"data" => %{"id" => opened}} =
             conn |> post(path, command(1, "in_design")) |> json_response(200)

    set_time(opened, ~U[2026-12-01 09:00:00.000000Z])

    close = Map.put(command(2, "todo"), "minutes", 25)

    assert %{"data" => %{"sequence" => 3, "reported_minutes" => 25, "source" => "rest"} = receipt} =
             conn |> post(path, close) |> json_response(200)

    assert conn |> post(path, command(3, "failed")) |> json_response(200)

    assert %{
             "data" => %{
               "status_sequence" => 4,
               "effective_minutes" => 25.0,
               "entries" => entries
             }
           } =
             conn |> get(log) |> json_response(200)

    assert length(entries) == 4

    assert %{"data" => ^receipt} = conn |> post(path, close) |> json_response(200)

    assert %{"error" => "request_id_conflict"} =
             conn |> post(path, Map.put(close, "minutes", 0)) |> json_response(409)

    assert %{"error" => "requirement_version_conflict"} =
             conn |> post(path, command(3, "cancelled")) |> json_response(409)

    assert %{"error" => "invalid_requirement_transition"} =
             conn |> post(path, command(4, "failed")) |> json_response(422)

    for attrs <- [Map.put(close, "minutes", nil), Map.put(close, "review_evidence", %{})] do
      assert %{"error" => "validation_error"} = conn |> post(path, attrs) |> json_response(422)
    end

    assert %{"error" => "unauthorized"} = build_conn() |> post(path, close) |> json_response(401)
    assert response(delete(conn, ~p"/api/v1/requirements/#{id}"), 204)

    assert %{"error" => "requirement_read_only"} =
             conn |> post(path, command(4, "backlog")) |> json_response(409)

    # Archiving does not invalidate a previously accepted receipt or settle again.
    assert %{"data" => ^receipt} = conn |> post(path, close) |> json_response(200)

    assert %{
             "data" => %{
               "status_sequence" => 4,
               "effective_minutes" => 25.0,
               "entries" => ^entries
             }
           } =
             conn |> get(log) |> json_response(200)
  end

  test "hard cut rejects old-only status vocabulary but retains cancelled", %{conn: conn} do
    assert %{"data" => %{"id" => id}} =
             conn |> post(~p"/api/v1/requirements", %{title: "Cutover"}) |> json_response(201)

    path = ~p"/api/v1/requirements/#{id}/transitions"
    options = "must be one of: backlog, in_design, todo, in_progress, done, failed, cancelled"

    for old <-
          ~w(waiting_analysis analyzing waiting_execution executing waiting_acceptance accepting completed) do
      assert %{"error" => "validation_error", "details" => %{"to_status" => [^options]}} =
               conn |> post(path, command(1, old)) |> json_response(422)

      assert %{"error" => "bad_request", "details" => %{"status" => [^options]}} =
               conn |> get(~p"/api/v1/requirements", status: old) |> json_response(400)
    end

    assert %{"data" => %{"sequence" => 2, "to_status" => "cancelled"}} =
             conn |> post(path, command(1, "cancelled")) |> json_response(200)
  end

  defp command(sequence, status) do
    %{
      "command_id" => Ecto.UUID.generate(),
      "expected_sequence" => sequence,
      "to_status" => status
    }
  end

  defp set_time(id, occurred_at) do
    Repo.get!(StatusEntry, id)
    |> Ecto.Changeset.change(occurred_at: occurred_at)
    |> Repo.update!()
  end
end
