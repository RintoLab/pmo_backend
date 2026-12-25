defmodule RintoPMOWeb.MCP.RequirementEventsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import Ecto.Query
  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.EventBus.{ProcessEvent, Receipt}
  alias RintoPMO.{Repo, Requirements}
  alias RintoPMO.Requirements.Requirement
  alias RintoPMOWeb.MCP.FixtureServer, as: MCP

  setup do
    %{rest: authenticate(build_conn()), parent_id: insert(:requirement).id}
  end

  test "REST and MCP emit the same facts for create, metadata edit and transition", ctx do
    opts = %{"title" => "Export", "parent_id" => ctx.parent_id}

    assert %{"data" => %{"id" => rest_id}} =
             ctx.rest |> post(~p"/api/v1/requirements", opts) |> json_response(201)

    assert {:ok, %{"id" => mcp_id}} = call(MCP, "requirement-create", opts)

    update = %{"title" => " Renamed ", "priority" => 2, "description" => ""}
    rest_path = ~p"/api/v1/requirements/#{rest_id}"
    transition_path = ~p"/api/v1/requirements/#{rest_id}/transitions"

    for result <- ["updated", "unchanged"] do
      assert %{"data" => %{"title" => "Renamed", "result" => ^result}} =
               ctx.rest |> patch(rest_path, body_command(update, rest_id)) |> json_response(200)

      assert {:ok, %{"result" => ^result}} =
               call(
                 MCP,
                 "requirement-update",
                 Map.put(body_command(update, mcp_id), "id", mcp_id)
               )
    end

    # Repeating the same edit against the current version on the other transport is a no-op.
    assert {:ok, %{"result" => "unchanged"}} =
             call(
               MCP,
               "requirement-update",
               Map.put(body_command(update, rest_id), "id", rest_id)
             )

    assert %{"data" => %{"title" => "Renamed", "result" => "unchanged"}} =
             ctx.rest
             |> patch(~p"/api/v1/requirements/#{mcp_id}", body_command(update, mcp_id))
             |> json_response(200)

    transition = %{
      "command_id" => Ecto.UUID.generate(),
      "expected_sequence" => 1,
      "to_status" => "in_design"
    }

    mcp_transition = Map.put(transition, "id", mcp_id)

    assert %{"data" => rest_entry} =
             ctx.rest |> post(transition_path, transition) |> json_response(200)

    assert {:ok, mcp_entry} = call(MCP, "requirement-transition", mcp_transition)

    assert %{"data" => ^rest_entry} =
             ctx.rest |> post(transition_path, transition) |> json_response(200)

    assert {:ok, ^mcp_entry} = call(MCP, "requirement-transition", mcp_transition)

    for {id, entry_id, occurred_at} <- [
          {rest_id, rest_entry["id"], rest_entry["occurred_at"]},
          {mcp_id, mcp_entry.id, mcp_entry.occurred_at}
        ] do
      identity = %{"requirement_id" => id, "parent_id" => ctx.parent_id}

      assert_event(id, "requirement.created", identity)

      assert_event(
        id,
        "requirement.updated",
        Map.put(identity, "changed_fields", ["priority", "title"])
      )

      receipt =
        assert_event(
          id,
          "requirement.status_changed",
          Map.merge(identity, %{
            "is_leaf" => true,
            "from_status" => "backlog",
            "to_status" => "in_design",
            "sequence" => 2,
            "reported_minutes" => nil,
            "occurred_at" => occurred_at
          })
        )

      assert receipt.event_id == entry_id
    end

    # Exactly one receipt and routing job per successful underlying change.
    assert Repo.aggregate(Receipt, :count) == 6

    assert Repo.aggregate(from(j in Oban.Job, where: j.worker == ^inspect(ProcessEvent)), :count) ==
             6
  end

  test "rejected writes on either surface leave no receipts, jobs or requirement changes", ctx do
    requirement = insert(:requirement, title: "Original")
    id = requirement.id
    # The attachment guard runs after the INSERT/UPDATE, exercising rollback.
    attrs = %{
      "title" => "Will not be saved",
      "description" => "[Missing](rinto://attachment/#{Ecto.UUID.generate()})"
    }

    assert %{"error" => "validation_error", "details" => %{"attachments" => [_]}} =
             ctx.rest |> post(~p"/api/v1/requirements", attrs) |> json_response(422)

    assert refusal!(call(MCP, "requirement-create", attrs)) =~ "422 (validation_error)"

    legacy_edit =
      Map.put(attrs, "expected_legacy_body", %{
        "title" => requirement.title,
        "description" => requirement.description
      })

    assert %{"error" => "validation_error", "details" => %{"expected_legacy_body" => _}} =
             ctx.rest |> patch(~p"/api/v1/requirements/#{id}", legacy_edit) |> json_response(422)

    assert {:error, %FastestMCP.Error{code: :invalid_params}} =
             call(MCP, "requirement-update", Map.put(legacy_edit, "id", id))

    bad_ref_edit = body_command(attrs, id)

    assert %{"error" => "validation_error", "details" => %{"attachments" => [_]}} =
             ctx.rest |> patch(~p"/api/v1/requirements/#{id}", bad_ref_edit) |> json_response(422)

    assert refusal!(call(MCP, "requirement-update", Map.put(bad_ref_edit, "id", id))) =~
             "422 (validation_error)"

    stale = %{
      "command_id" => Ecto.UUID.generate(),
      "expected_sequence" => 2,
      "to_status" => "in_design"
    }

    assert %{"error" => "requirement_version_conflict"} =
             ctx.rest
             |> post(~p"/api/v1/requirements/#{id}/transitions", stale)
             |> json_response(409)

    assert refusal!(call(MCP, "requirement-transition", Map.put(stale, "id", id))) =~
             "409 (requirement_version_conflict)"

    assert [%{id: ^id, status_sequence: 1}] =
             Repo.all(from(r in Requirement, where: r.id != ^ctx.parent_id))

    assert %{id: ^id, title: "Original", status_sequence: 1} =
             Requirements.get_requirement!(id)

    refute Repo.exists?(Receipt)
    refute Repo.exists?(Oban.Job)
  end

  test "the REST-only archive event is recorded on first archival, not refusal or retry", ctx do
    parent_id = ctx.parent_id

    assert %{"data" => %{"id" => id}} =
             ctx.rest
             |> post(~p"/api/v1/requirements", %{title: "Archival", parent_id: parent_id})
             |> json_response(201)

    path = ~p"/api/v1/requirements/#{id}"
    assert response(delete(ctx.rest, path), 422)
    assert [%Receipt{type: "requirement.created"}] = Repo.all(Receipt)

    command = %{command_id: Ecto.UUID.generate(), expected_sequence: 1, to_status: "cancelled"}

    assert %{"data" => _} =
             ctx.rest
             |> post(~p"/api/v1/requirements/#{id}/transitions", command)
             |> json_response(200)

    assert response(delete(ctx.rest, path), 204)
    assert response(delete(ctx.rest, path), 204)

    assert_event(id, "requirement.archived", %{"requirement_id" => id, "parent_id" => parent_id})
    assert Repo.aggregate(Receipt, :count) == 3

    assert Repo.aggregate(from(j in Oban.Job, where: j.worker == ^inspect(ProcessEvent)), :count) ==
             3
  end

  defp body_command(attrs, id) do
    %{body_revision_id: revision} = Requirements.get_requirement!(id)
    Map.put(attrs, "base_body_revision_id", revision)
  end

  defp assert_event(id, type, payload) do
    assert [%Receipt{source: "pmo", payload: ^payload} = receipt] =
             Repo.all(
               from(r in Receipt, where: r.type == ^type and r.payload["requirement_id"] == ^id)
             )

    assert {:ok, _} = Ecto.UUID.cast(receipt.event_id)
    assert job = Repo.get!(Oban.Job, receipt.job_id)
    assert job.worker == inspect(ProcessEvent)
    assert job.args == %{"receipt_id" => receipt.id}
    receipt
  end
end
