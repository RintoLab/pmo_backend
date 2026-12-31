defmodule RintoPMOWeb.MCP.ServerTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMOWeb.MCP.Capabilities
  alias RintoPMOWeb.MCP.FixtureEndpoint
  alias RintoPMOWeb.MCP.FixtureServer, as: All
  alias RintoPMOWeb.MCP.ResourceReleaseFixtureServer
  alias RintoPMOWeb.MCP.Servers.All, as: PublishedAll
  alias RintoPMOWeb.MCP.Toolsets

  describe "authentication" do
    test "refuses a call without the token" do
      assert {:error, %FastestMCP.Error{code: :unauthorized}} =
               call(
                 All,
                 "document-show",
                 %{"id" => UUIDv7.generate()},
                 %{"headers" => %{}}
               )
    end

    test "refuses a wrong token" do
      assert {:error, %FastestMCP.Error{code: :unauthorized}} =
               call(All, "document-show", %{"id" => UUIDv7.generate()}, %{
                 "authorization" => "Bearer not-the-token"
               })
    end
  end

  describe "registry" do
    test "registers every classified tool and no others" do
      names = All.server([]).tools |> Enum.map(& &1.name) |> Enum.sort()

      assert names == Toolsets.names(:all)
      assert length(Enum.filter(names, &String.starts_with?(&1, "document-"))) == 21
      refute Enum.any?(names, &String.starts_with?(&1, "doc_"))

      assert Enum.filter(names, &String.starts_with?(&1, ["attachment-", "attachment_"])) ==
               ~w(attachment-get_download_url attachment-prepare_upload)

      assert Enum.filter(names, &String.starts_with?(&1, ["reference-", "reference_"])) == []
      assert Enum.filter(names, &String.starts_with?(&1, ["link-", "link_"])) == ~w(link-convert)

      for tool <- ~w(requirement-bind_multica_issue requirement-transition
                      requirement-set_estimate requirement-schedule) do
        assert tool in names
      end

      refute Enum.any?(names, &String.starts_with?(&1, "requirement_estimate"))
      refute "bind_requirement_issue" in names
      refute "requirement_prioritize" in names
      refute "topic_create" in names
    end

    test "the registry publishes protocol names, not stored grant keys" do
      definition = All.server([])
      assert Capabilities.publish(definition, ["tool:workset_list"]).tools == []

      server = Capabilities.publish(definition, ["tool:draft_book-list"])
      assert [%{name: "draft_book-list"}] = server.tools

      assert %{tools: [%{name: "draft_book-list", key: "tool:draft_book-list", aliases: []}]} =
               Capabilities.catalog(server)
    end

    test "publishes 94 tools, 1 prompt, 9 resource templates, and 10 permissions with no Skill components" do
      catalog = Capabilities.catalog(PublishedAll.server([]))
      assert length(catalog.tools) == 94
      assert length(catalog.prompts) == 1
      assert length(catalog.resource_templates) == 9
      assert length(catalog.permissions) == 10
      assert catalog.resources == []

      all_entries = catalog |> Map.values() |> List.flatten()
      refute Enum.any?(all_entries, &String.contains?(&1.key, "skill"))
      refute Enum.any?(all_entries, &String.contains?(&1.name, "skill"))
    end

    test "removes a catalog entry when its publication is withdrawn" do
      public = Capabilities.catalog(ResourceReleaseFixtureServer.server([]))
      assert Enum.any?(public.tools, &(&1.key == "tool:label-list"))

      hidden =
        [unpublished: ["tool:label-list"]]
        |> ResourceReleaseFixtureServer.server()
        |> Capabilities.catalog()

      assert hidden.tools == Enum.reject(public.tools, &(&1.key == "tool:label-list"))
    end

    test "retains the toolset classifications" do
      assert "document-update_content" in Toolsets.names(:architect)
      refute "document-update_content" in Toolsets.names(:dev)

      for toolset <- Toolsets.toolsets() do
        assert "requirement-list" in Toolsets.names(toolset)
      end
    end
  end

  # Through FastestMCP's HTTP transport on the isolated fixture server.
  describe "over HTTP" do
    test "advertises and serves the retained prompts on the isolated fixture", %{conn: conn} do
      path = "/mcp"

      assert %{"result" => %{"capabilities" => %{"prompts" => %{}}}} =
               conn |> mcp_request(path, "server/discover") |> json_response(200)

      assert %{"result" => %{"prompts" => prompts}} =
               conn |> mcp_request(path, "prompts/list") |> json_response(200)

      for {name, arg, value, instruction, boundary} <- [
            {"review_habit_candidates", "source", "RINTO-91 comment", "registered_via.source",
             "不确认"}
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
            %{params | "arguments" => %{}}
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
