defmodule RintoPMOWeb.MCP.ServerTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMOWeb.MCP.Capabilities
  alias RintoPMOWeb.MCP.FixtureEndpoint
  alias RintoPMOWeb.MCP.FixtureServer, as: All
  alias RintoPMOWeb.MCP.Guides
  alias RintoPMOWeb.MCP.Toolsets

  describe "authentication" do
    test "refuses a call without the token" do
      assert {:error, %FastestMCP.Error{code: :unauthorized}} =
               call(
                 All,
                 "task_show",
                 %{"task_id" => UUIDv7.generate()},
                 %{"headers" => %{}}
               )
    end

    test "refuses a wrong token" do
      assert {:error, %FastestMCP.Error{code: :unauthorized}} =
               call(All, "task_show", %{"task_id" => UUIDv7.generate()}, %{
                 "authorization" => "Bearer not-the-token"
               })
    end
  end

  describe "registry" do
    test "registers every classified tool and no others" do
      names = All.server([]).tools |> Enum.map(& &1.name) |> Enum.sort()

      assert names == Toolsets.names(:all)
      assert length(Enum.filter(names, &String.starts_with?(&1, "document-"))) == 14
      refute Enum.any?(names, &String.starts_with?(&1, "doc_"))

      assert Enum.filter(names, &String.starts_with?(&1, ["attachment-", "attachment_"])) ==
               ~w(attachment-get_download_url attachment-prepare_upload)

      assert Enum.filter(names, &String.starts_with?(&1, ["reference-", "reference_"])) ==
               ~w(reference-resolve reference_read)

      for tool <- ~w(bind_requirement_issue requirement-transition requirement_tracking
                      requirement-set_estimate requirement-schedule) do
        assert tool in names
      end

      refute Enum.any?(names, &String.starts_with?(&1, "requirement_estimate"))
      refute "requirement_prioritize" in names
      refute "topic_create" in names
    end

    test "publishing a canonical tool does not publish or advertise its old alias" do
      definition = All.server([])
      server = Capabilities.publish(definition, ["tool:workset_list"])

      assert [%{name: "workset_list"}] = server.tools
      assert %{tools: [%{key: "tool:workset_list", aliases: []}]} = Capabilities.catalog(server)

      both = Capabilities.publish(definition, ["tool:workset_list", "tool:review_list"])

      assert %{tools: [%{key: "tool:workset_list", aliases: ["review_list"]}]} =
               Capabilities.catalog(both)
    end

    test "retains the toolset classifications" do
      assert "document-update_content" in Toolsets.names(:architect)
      refute "document-update_content" in Toolsets.names(:dev)

      for toolset <- Toolsets.toolsets() do
        assert "actor_list" in Toolsets.names(toolset)
      end
    end
  end

  describe "guide" do
    test "serves native MCP workflow text for the tools this server has" do
      assert {:ok, guide} =
               call(All, "guide", %{"name" => "rinto-task-execution"})

      assert guide =~ "`task_claim`"
      assert guide =~ "# 执行 Rinto 任务与查阅依据"
      assert guide =~ "`actor_list`"
      refute guide =~ "description: "
      refute guide =~ "rinto-pmo "
      refute guide =~ "`document-update_content`"
      refute guide =~ "`job_show`"
    end

    test "serves native document guidance with topic creation and human review boundaries" do
      assert {:ok, guide} =
               call(All, "guide", %{"name" => "rinto-document-authoring"})

      assert guide =~ "# 在 MCP 中写文档"
      assert guide =~ "`document-create`"
      refute guide =~ "`topic_create`"
      assert guide =~ "`document-update_content`"
      assert guide =~ "`document-get_content`"
      assert guide =~ "只有安装所有者可明确选择改动并发版"
      refute guide =~ "rinto-pmo "
    end

    test "code guidance directs source access outside PMO" do
      assert {:ok, guide} =
               call(All, "guide", %{"name" => "rinto-code-reference"})

      assert guide =~ "# 通过 MCP 确认代码依据"
      refute guide =~ "`project_show`"
      assert guide =~ "不提供仓库检出、文件读取、代码搜索或远端文件系统访问"
      refute guide =~ "rinto-pmo "
    end

    test "an unknown guide fails schema validation" do
      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(All, "guide", %{"name" => "not-a-registered-guide"})
    end
  end

  # Through FastestMCP's HTTP transport on the isolated fixture server.
  describe "over HTTP" do
    test "serves the combined registry and all guides at /mcp", %{conn: conn} do
      first = conn |> mcp_request("/mcp", "tools/list") |> json_response(200)
      assert %{"result" => %{"tools" => tools, "nextCursor" => cursor}} = first

      second =
        build_conn()
        |> mcp_authenticate()
        |> mcp_request("/mcp", "tools/list", %{"cursor" => cursor})
        |> json_response(200)

      assert %{"result" => %{"tools" => remaining} = page} = second
      refute Map.has_key?(page, "nextCursor")
      assert Enum.sort(Enum.map(tools ++ remaining, & &1["name"])) == Toolsets.names(:all)

      conn = build_conn() |> mcp_authenticate() |> mcp_request("/mcp", "server/discover")
      assert %{"result" => %{"instructions" => instructions}} = json_response(conn, 200)

      for name <- Guides.all_names() do
        assert instructions =~ "- #{name}: "
      end
    end

    test "advertises and serves both habit prompts and the lifecycle guide", %{conn: conn} do
      path = "/mcp"

      assert %{"result" => %{"capabilities" => %{"prompts" => %{}}}} =
               conn |> mcp_request(path, "server/discover") |> json_response(200)

      assert %{"result" => %{"prompts" => prompts}} =
               conn |> mcp_request(path, "prompts/list") |> json_response(200)

      sources =
        JSON.encode!([%{source_id: UUIDv7.generate(), source_revision_id: UUIDv7.generate()}])

      for {name, arg, value, instruction, boundary} <- [
            {"review_habit_candidates", "source", "RINTO-91 comment", "registered_via.source",
             "不确认"},
            {"skill-prepare", "sources", sources, "不能以当前版或其他版代替", "不自动保存"}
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
        assert text =~ boundary
      end

      assert {:ok, guide} =
               call(All, "guide", %{"name" => "habit-lifecycle"})

      assert guide =~ "review_habit_candidates"
      assert guide =~ "skill-prepare"
      assert guide =~ "`habit_skill_read`"
      assert guide =~ "`skill_submit`"
      assert guide =~ "`fact_skill_read`"
      assert guide =~ "`habit_archive`"

      server = All
      assert {:ok, []} = call(server, "habit_list", %{})
      assert {:ok, []} = call(server, "skill_list", %{})
      assert {:ok, []} = call(server, "label_list", %{})
    end

    test "habit prompt retrieval requires authentication and validates arguments", %{conn: conn} do
      path = "/mcp"

      params = %{
        "name" => "review_habit_candidates",
        "arguments" => %{"source" => "  "}
      }

      assert mcp_request(build_conn(), path, "prompts/get", params).status == 401

      for params <- [
            params,
            %{params | "arguments" => %{}},
            %{"name" => "skill-prepare", "arguments" => %{"sources" => "not-json"}}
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
          "/mcp",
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
      conn = mcp_request(build_conn(), "/mcp", "tools/list")

      assert conn.status == 401
      assert [_challenge] = get_resp_header(conn, "www-authenticate")
    end

    test "an obsolete header does not bypass content validation", %{conn: conn} do
      conn =
        conn
        |> put_req_header("x-rinto-conversation-id", UUIDv7.generate())
        |> mcp_request("/mcp", "tools/call", %{
          "name" => "document-update_content",
          "arguments" => %{
            "document_id" => UUIDv7.generate(),
            "base_revision_id" => UUIDv7.generate(),
            "body" => "Not a content update field"
          }
        })

      assert %{"error" => %{"code" => -32_602}} = json_response(conn, 200)
    end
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
    |> dispatch(FixtureEndpoint, :post, path, JSON.encode!(body))
  end
end
