defmodule RintoPMOWeb.MCP.RequirementTrackingToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.DocumentsMock
  alias RintoPMOWeb.MCP.{Reply, Servers.All}

  test "binding a Multica issue leaves the lifecycle unchanged; both contracts share detail" do
    rest = authenticate(build_conn())
    project = insert(:project)

    assert %{"data" => %{"id" => id, "multica_issues" => []}} =
             rest
             |> post(~p"/api/v1/requirements", %{project_slug: project.slug, title: "Linked"})
             |> json_response(201)

    issue_id = Ecto.UUID.generate()

    binding = %{
      "requirement_id" => id,
      "issue_id" => issue_id,
      "workspace_slug" => "test-workspace"
    }

    assert {:ok, %{requirement_id: ^id, issue_id: ^issue_id}} =
             call(All, "bind_requirement_issue", binding)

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
               to_status: "analyzing"
             })
             |> json_response(200)

    assert %{
             "data" => %{
               "status" => "analyzing",
               "tracking" => %{"kind" => "leaf"},
               "multica_issues" => refs
             }
           } =
             rest |> get(path) |> json_response(200)

    expect(DocumentsMock, :list_documents, fn %{requirement_id: ^id} -> [] end)

    assert {:ok,
            %{
              "status" => "analyzing",
              "tracking" => %{"kind" => "leaf"},
              "multica_issues" => ^refs
            }} =
             call(All, "requirement_show", %{"id" => id})
  end

  test "REST requests, MCP estimation and shared reads use one snapshot and attribution",
       %{current_actor: estimator, human_actor: owner} do
    rest = authenticate(build_conn())
    p = insert(:project)

    for {title, narrative, minutes, reasoning} <- [
          {"改字段标签", "只换字段文案，不改行为", 20, "文案与页面验证"},
          {"历史数据迁移", "跨系统迁移并对账，核对异常记录", 480, "迁移、异常排查与对账风险"}
        ] do
      created =
        rest
        |> post(~p"/api/v1/requirements", %{
          project_slug: p.slug,
          title: title,
          description: narrative
        })

      assert %{
               "data" => %{
                 "id" => id,
                 "status" => "waiting_analysis",
                 "status_sequence" => 1,
                 "tracking" => %{"latest_request" => nil}
               }
             } =
               json_response(created, 201)

      path = ~p"/api/v1/requirements/#{id}/transitions"

      for {status, sequence} <- [{"analyzing", 1}, {"waiting_execution", 2}] do
        assert %{"data" => %{"to_status" => ^status}} =
                 rest
                 |> post(path, %{
                   command_id: Ecto.UUID.generate(),
                   to_status: status,
                   expected_sequence: sequence
                 })
                 |> json_response(200)
      end

      request_id = Ecto.UUID.generate()

      args = %{
        "id" => id,
        "request_id" => request_id,
        "kind" => "initial",
        "expected_sequence" => 3,
        "expected_scope_revision" => 1
      }

      assert refusal!(call(All, "requirement_estimate_request", args)) =~ "403"

      assert %{"data" => %{"state" => "pending", "requested_by" => owner_id, "id" => ^request_id}} =
               rest
               |> post(~p"/api/v1/requirements/#{id}/estimate-requests", Map.delete(args, "id"))
               |> json_response(202)

      assert owner_id == owner.id
      read_args = Map.take(args, ["id", "request_id"])

      assert {:ok, %{state: :pending, input: %{"title" => ^title, "description" => ^narrative}}} =
               call(All, "requirement_estimate_request_show", read_args)

      result = %{
        "estimated_minutes" => minutes,
        "difficulty" => "按需求文本判断",
        "rationale" => reasoning,
        "uncertainty" => "冷启动，无历史参照",
        "skill_version" => "fixture-estimator/v1",
        "reference_snapshot_ids" => []
      }

      resolve =
        Map.merge(read_args, %{"attempt" => 1, "state" => "succeeded", "result" => result})

      assert {:ok, %{state: :succeeded, estimated_by: actor_id, result: ^result} = snapshot} =
               call(All, "requirement_estimate_resolve", resolve)

      assert actor_id == estimator.id

      assert {:ok, ^snapshot} = call(All, "requirement_estimate_resolve", resolve)

      assert %{"data" => data} =
               rest
               |> get(~p"/api/v1/requirements/#{id}/estimate-requests/#{request_id}")
               |> json_response(200)

      assert data == Reply.as_json(snapshot)

      assert %{
               "data" => %{
                 "kind" => "leaf",
                 "remaining_minutes" => remaining,
                 "current_estimate" => ^data
               }
             } =
               rest |> get(~p"/api/v1/requirements/#{id}/tracking") |> json_response(200)

      assert remaining == minutes

      assert {:ok, %{entries: [%{actor_id: ^owner_id}, %{sequence: 2}, %{sequence: 3}]}} =
               call(All, "requirement_status_log", %{"id" => id})
    end
  end
end
