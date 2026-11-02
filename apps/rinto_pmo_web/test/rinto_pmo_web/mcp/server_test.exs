defmodule RintoPMOWeb.MCP.ServerTest do
  use RintoPMOWeb.ConnCase, async: true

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

      assert length(Toolsets.names(:all)) == 43
      assert Toolsets.names(:dev) -- Toolsets.names(:all) == []
      assert "doc_propose" in Toolsets.names(:architect)
      refute "doc_propose" in Toolsets.names(:dev)
    end

    test "guides are listed only on the servers that offer them" do
      assert Guides.names(:dev) == ["rinto-task-cancellation", "rinto-task-execution"]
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

    test "serves the skill's own text behind the tools this server has" do
      assert {:ok, guide} =
               call(Toolsets.server(:dev), "guide", %{"name" => "rinto-task-execution"})

      assert guide =~ "| `rinto-pmo task claim <task-id>` | `task_claim` |"
      assert guide =~ "# 执行 Rinto 任务与查阅项目文档"
      refute guide =~ "description: "
      refute guide =~ "| `rinto-pmo doc propose"
      refute guide =~ "`job_show`"
    end

    test "says what replaces a command that has no tool" do
      assert {:ok, guide} =
               call(Toolsets.server(:all), "guide", %{"name" => "rinto-document-authoring"})

      assert guide =~ "`rinto-pmo doc create"
      assert guide =~ "`rinto-pmo repo checkout"
      assert guide =~ "`project_show` for the repository URL"
      assert guide =~ "`rinto-pmo update` | nothing to do"
    end

    test "a guide from another toolset fails schema validation" do
      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(Toolsets.server(:dev), "guide", %{"name" => "rinto-code-reference"})
    end
  end

  describe "the topic header" do
    test "wins over a topic_id that disagrees with it" do
      conversation_id = UUIDv7.generate()
      other_id = UUIDv7.generate()

      assert refusal!(
               call(
                 Toolsets.server(:all),
                 "doc_propose",
                 %{
                   "document_id" => UUIDv7.generate(),
                   "base_revision_id" => UUIDv7.generate(),
                   "body" => "x",
                   "topic_id" => other_id
                 },
                 caller(conversation_id)
               )
             ) =~ "only write to its own topic"
    end

    test "is used when the arguments name no topic" do
      conversation_id = UUIDv7.generate()

      assert refusal!(
               call(
                 Toolsets.server(:all),
                 "doc_propose",
                 %{
                   "document_id" => UUIDv7.generate(),
                   "base_revision_id" => UUIDv7.generate(),
                   "title" => "New",
                   "body" => "x"
                 },
                 caller(conversation_id)
               )
             ) =~ "nothing to propose"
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
          mcp_request(build_conn() |> authenticate(), Toolsets.path(toolset), "server/discover")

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

    test "answers a missing token with the challenge MCP clients look for" do
      conn = mcp_request(build_conn(), "/mcp/all", "tools/list")

      assert conn.status == 401
      assert [_challenge] = get_resp_header(conn, "www-authenticate")
    end

    test "carries the topic header to the tool", %{conn: conn} do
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
