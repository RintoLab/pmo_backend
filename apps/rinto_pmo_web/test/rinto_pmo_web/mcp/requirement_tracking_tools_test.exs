defmodule RintoPMOWeb.MCP.RequirementTrackingToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.Tracking
  alias RintoPMOWeb.MCP.FixtureServer, as: All
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCPHelpers

  test "binding a Multica issue leaves the lifecycle unchanged; both contracts share detail" do
    rest = authenticate(build_conn())

    assert %{"data" => %{"id" => id, "multica_issues" => []}} =
             rest
             |> post(~p"/api/v1/requirements", %{title: "Linked"})
             |> json_response(201)

    issue_id = Ecto.UUID.generate()

    binding = %{
      "requirement_id" => id,
      "issue_id" => issue_id,
      "workspace_slug" => "test-workspace"
    }

    assert {:ok, %{requirement_id: ^id, issue_id: ^issue_id}} =
             call(All, "requirement-bind_multica_issue", binding)

    path = ~p"/api/v1/requirements/#{id}"

    assert %{
             "data" => %{"status_sequence" => 1, "multica_issues" => [%{"issue_id" => ^issue_id}]}
           } =
             rest |> get(path) |> json_response(200)

    assert %{"data" => %{"sequence" => 2}} =
             rest
             |> post(~p"/api/v1/requirements/#{id}/transitions", %{
               command_id: Ecto.UUID.generate(),
               expected_sequence: 1,
               to_status: "in_design"
             })
             |> json_response(200)

    assert %{
             "data" => %{
               "status" => "in_design",
               "tracking" => %{"kind" => "leaf"},
               "multica_issues" => refs
             }
           } =
             rest |> get(path) |> json_response(200)

    assert {:ok,
            %{
              "status" => "in_design",
              "tracking" => %{"kind" => "leaf"},
              "multica_issues" => ^refs
            }} =
             FastestMCP.read_resource(All, "rinto://requirement/#{id}", auth_input: caller())
             |> resource_json()
  end

  test "MCP writers and REST share only the last complete estimate", ctx do
    rest = authenticate(build_conn())

    assert %{"data" => %{"id" => id, "body_revision_id" => rev}} =
             rest
             |> post(~p"/api/v1/requirements", %{title: "No tasks"})
             |> json_response(201)

    first = %{
      "optimistic" => 15,
      "likely" => 30,
      "pessimistic" => 60,
      "difficulty" => 3,
      "complexity" => 1
    }

    last = %{
      "optimistic" => 30,
      "likely" => 60,
      "pessimistic" => 120,
      "difficulty" => 5,
      "complexity" => 4
    }

    tool = "requirement-set_estimate"

    assert {:ok, %{expected: 33}} = call(All, tool, Map.put(first, "id", id))

    second_writer = insert(:multica_agent)

    assert {:ok, _, token} =
             MCPHelpers.issue(ctx.human_actor, second_writer.id, [
               "tool:requirement_set_estimate"
             ])

    auth = %{"authorization" => "Bearer " <> token}
    assert {:ok, latest} = call(All, tool, Map.put(last, "id", id), auth)
    assert Reply.as_json(latest) == Map.put(last, "expected", 65)

    for field <- ["difficulty", "complexity"] do
      assert {:error, %{code: :invalid_params}} =
               call(All, tool, last |> Map.delete(field) |> Map.put("id", id), auth)
    end

    assert {:ok, _, read_token} =
             MCPHelpers.issue(ctx.human_actor, second_writer.id, [
               "resource_template:rinto://requirement/{id}"
             ])

    assert {:error, %{code: :filtered}} =
             call(All, tool, Map.put(first, "id", id), %{
               "authorization" => "Bearer " <> read_token
             })

    path = ~p"/api/v1/requirements/#{id}"
    expected = Reply.as_json(latest)

    assert %{
             "data" => %{
               "tracking" => %{"estimate" => ^expected},
               "workload" => %{"task_count" => 0}
             }
           } =
             rest |> get(path) |> json_response(200)

    assert %{"data" => %{"tracking" => %{"estimate" => ^expected}}} =
             rest
             |> patch(path, %{title: "After edit", base_body_revision_id: rev})
             |> json_response(200)

    assert %{"error" => "invalid_requirement_estimate"} =
             rest
             |> put(~p"/api/v1/requirements/#{id}/estimate", Map.delete(first, "likely"))
             |> json_response(422)

    assert %{"data" => ^expected} =
             rest |> put(~p"/api/v1/requirements/#{id}/estimate", last) |> json_response(200)

    assert {:ok, %{estimate: ^latest}} = Tracking.summary(id)

    assert {:ok, %{entries: [%{sequence: 1}]}} =
             Tracking.status_log(id)

    assert Repo.all(Receipt) |> Enum.map(& &1.type) |> Enum.sort() ==
             ["requirement.created", "requirement.updated"]
  end

  defp resource_json({:ok, %{contents: [%{content: text}]}}), do: JSON.decode(text)
end
