defmodule RintoPMOWeb.MCP.ServerTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMOWeb.MCP.Guides
  alias RintoPMOWeb.MCP.Toolsets

  describe "authentication" do
    test "refuses a call without the token" do
      assert {:error, %FastestMCP.Error{code: :unauthorized}} =
               call(
                 Toolsets.server(:all),
                 "task_show",
                 %{"task_id" => UUIDv7.generate()},
                 %{"headers" => %{}}
               )
    end

    test "refuses a wrong token" do
      assert {:error, %FastestMCP.Error{code: :unauthorized}} =
               call(Toolsets.server(:all), "task_show", %{"task_id" => UUIDv7.generate()}, %{
                 "authorization" => "Bearer not-the-token"
               })
    end
  end

  describe "toolsets" do
    test "offer the tools the design assigns, and every definition has a home" do
      for toolset <- Toolsets.toolsets() do
        server = Toolsets.server(toolset)

        names =
          server.server([])
          |> Map.fetch!(:tools)
          |> Enum.map(& &1.name)
          |> Enum.sort()

        assert names == Toolsets.names(toolset)
      end

      tools = Toolsets.names(:all)
      assert length(tools) == 99
      refute "requirement_estimate" in tools
      refute "requirement_prioritize" in tools
      assert Toolsets.names(:dev) -- Toolsets.names(:all) == []
      assert "doc_propose" in Toolsets.names(:architect)
      refute "doc_propose" in Toolsets.names(:dev)

      for toolset <- Toolsets.toolsets() do
        assert "actor_list" in Toolsets.names(toolset)
      end

      refute "topic_create" in Toolsets.names(:all)
    end

    test "guides are listed only on the servers that offer them" do
      assert Guides.names(:dev) == [
               "habit-lifecycle",
               "rinto-task-cancellation",
               "rinto-task-execution"
             ]

      assert "rinto-code-reference" in Guides.names(:architect)
      refute "rinto-code-reference" in Guides.names(:pm)
      assert Guides.names(:all) == Guides.all_names()
    end

    test "each toolset's instructions list its own guides" do
      instructions = Guides.instructions(:dev)

      assert instructions =~ "- rinto-task-execution: "
      assert instructions =~ "- rinto-task-cancellation: "
      refute instructions =~ "rinto-document-authoring"
      assert instructions =~ "developer tools"
    end
  end

  describe "guide" do
    test "the guide tool's description carries the list, because not every client shows instructions" do
      description = guide_tool(:dev).description

      assert description =~ "rinto-task-execution: "
      assert description =~ "rinto-task-cancellation: "
      refute description =~ "rinto-requirements"
    end

    test "serves native MCP workflow text for the tools this server has" do
      assert {:ok, guide} =
               call(Toolsets.server(:dev), "guide", %{"name" => "rinto-task-execution"})

      assert guide =~ "`task_claim`"
      assert guide =~ "# 执行 Rinto 任务与查阅依据"
      assert guide =~ "`actor_list`"
      refute guide =~ "description: "
      refute guide =~ "rinto-pmo "
      refute guide =~ "`doc_propose`"
      refute guide =~ "`job_show`"
    end

    test "serves native document guidance with topic creation and human review boundaries" do
      assert {:ok, guide} =
               call(Toolsets.server(:all), "guide", %{"name" => "rinto-document-authoring"})

      assert guide =~ "# 在 MCP 中写文档"
      assert guide =~ "`doc_create`"
      refute guide =~ "`topic_create`"
      assert guide =~ "你写，人审"
      refute guide =~ "rinto-pmo "
    end

    test "code guidance directs source access outside PMO" do
      assert {:ok, guide} =
               call(Toolsets.server(:architect), "guide", %{"name" => "rinto-code-reference"})

      assert guide =~ "# 通过 MCP 确认代码依据"
      assert guide =~ "`project_show`"
      assert guide =~ "不提供仓库检出、文件读取、代码搜索或远端文件系统访问"
      refute guide =~ "rinto-pmo "
    end

    test "a guide from another toolset fails schema validation" do
      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(Toolsets.server(:dev), "guide", %{"name" => "rinto-code-reference"})
    end
  end

  # Through the router and the endpoint, as a client reaches it: the host
  # check, the challenge on a missing token, and each address's own list.
  describe "over HTTP" do
    for toolset <- Toolsets.toolsets() do
      test "#{toolset} serves its own tools and guides at its own address", %{conn: conn} do
        toolset = unquote(toolset)

        conn = mcp_request(conn, Toolsets.path(toolset), "tools/list")
        assert %{"result" => %{"tools" => tools}} = json_response(conn, 200)

        assert Enum.sort(Enum.map(tools, & &1["name"])) == Toolsets.names(toolset)

        conn =
          mcp_request(
            build_conn() |> mcp_authenticate(),
            Toolsets.path(toolset),
            "server/discover"
          )

        assert %{"result" => result} = json_response(conn, 200)
        instructions = result["instructions"]

        for name <- Guides.names(toolset) do
          assert instructions =~ "- #{name}: "
        end

        for name <- Guides.all_names() -- Guides.names(toolset) do
          refute instructions =~ "- #{name}: "
        end
      end
    end

    for toolset <- Toolsets.toolsets() do
      test "#{toolset} advertises and serves both habit prompts and the lifecycle guide", %{
        conn: conn
      } do
        path = Toolsets.path(unquote(toolset))

        assert %{"result" => %{"capabilities" => %{"prompts" => %{}}}} =
                 conn |> mcp_request(path, "server/discover") |> json_response(200)

        assert %{"result" => %{"prompts" => prompts}} =
                 conn |> mcp_request(path, "prompts/list") |> json_response(200)

        habit_id = UUIDv7.generate()

        for {name, arg, value, instruction} <- [
              {"review_habit_candidates", "source", "RINTO-91 comment", "registered_via.source"},
              {"prepare_skill", "habit_ids", habit_id, "未覆盖"}
            ] do
          assert %{"arguments" => [%{"name" => ^arg, "required" => true}]} =
                   Enum.find(prompts, &(&1["name"] == name))

          assert %{"result" => %{"messages" => [message]}} =
                   conn
                   |> mcp_request(path, "prompts/get", %{
                     "name" => name,
                     "arguments" => %{arg => value}
                   })
                   |> json_response(200)

          assert %{"role" => "user", "content" => %{"type" => "text", "text" => text}} = message
          assert text =~ value
          assert text =~ instruction
          assert text =~ "不确认"
        end

        assert {:ok, guide} =
                 call(Toolsets.server(unquote(toolset)), "guide", %{"name" => "habit-lifecycle"})

        assert guide =~ "review_habit_candidates"
        assert guide =~ "prepare_skill"
        assert guide =~ "`habit_skill_read`"
        assert guide =~ "`skill_submit`"
        assert guide =~ "`fact_skill_read`"
        assert guide =~ "`habit_archive`"

        server = Toolsets.server(unquote(toolset))
        assert {:ok, []} = call(server, "habit_list", %{})
        assert {:ok, []} = call(server, "skill_list", %{})
        assert {:ok, []} = call(server, "label_list", %{})
      end
    end

    test "habit prompt retrieval requires authentication and validates arguments", %{conn: conn} do
      path = "/mcp/all"

      params = %{
        "name" => "review_habit_candidates",
        "arguments" => %{"source" => "  "}
      }

      assert mcp_request(build_conn(), path, "prompts/get", params).status == 401

      for params <- [
            params,
            %{params | "arguments" => %{}},
            %{"name" => "prepare_skill", "arguments" => %{"habit_ids" => "not-a-uuid"}}
          ] do
        assert %{"error" => %{"code" => -32_602}} =
                 conn |> mcp_request(path, "prompts/get", params) |> json_response(200)
      end
    end

    test "an authenticated MCP client can initialize", %{conn: conn} do
      params = %{
        "protocolVersion" => "2025-11-25",
        "capabilities" => %{},
        "clientInfo" => %{"name" => "upgrade-check", "version" => "1"}
      }

      conn =
        conn
        |> put_req_header("accept", "application/json, text/event-stream")
        |> put_req_header("content-type", "application/json")
        |> post(
          "/mcp/all",
          JSON.encode!(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "method" => "initialize",
            "params" => params
          })
        )

      assert %{"result" => %{"protocolVersion" => _, "serverInfo" => %{"name" => _}}} =
               json_response(conn, 200)
    end

    test "answers a missing token with the challenge MCP clients look for" do
      conn = mcp_request(build_conn(), "/mcp/all", "tools/list")

      assert conn.status == 401
      assert [_challenge] = get_resp_header(conn, "www-authenticate")
    end

    test "an obsolete header does not change proposal validation", %{conn: conn} do
      conversation_id = UUIDv7.generate()

      conn =
        conn
        |> put_req_header("x-rinto-conversation-id", conversation_id)
        |> mcp_request("/mcp/all", "tools/call", %{
          "name" => "doc_propose",
          "arguments" => %{
            "document_id" => UUIDv7.generate(),
            "base_revision_id" => UUIDv7.generate(),
            "title" => "New",
            "body" => "x"
          }
        })

      # Past the topic check, which is what the header is for, and stopped at
      # the input check: a request with no topic would have stopped first.
      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ "nothing to propose"
    end
  end

  defp guide_tool(toolset) do
    server = Toolsets.server(toolset)

    server.server([])
    |> Map.fetch!(:tools)
    |> Enum.find(&(&1.name == "guide"))
  end

  defp mcp_request(conn, path, method, params \\ %{}) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", meta)
    }

    conn = if name = params["name"], do: put_req_header(conn, "mcp-name", name), else: conn

    conn
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("mcp-protocol-version", "2026-07-28")
    |> put_req_header("mcp-method", method)
    |> post(path, JSON.encode!(body))
  end
end
