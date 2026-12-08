defmodule RintoPMOWeb.MCP.CredentialResourcesTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.MCPCredentials
  alias RintoPMOWeb.MCP.{Capabilities, ResourceFixtureServer}

  @exact "fixture://exact"
  @template "fixture://template/{id}"
  @resolved "fixture://template/one"

  test "registered resource and template grants match discovery and reads without granting new tools",
       %{current_actor: human} do
    agent = insert(:multica_agent)
    {:ok, _, old} = MCPCredentials.issue(human, agent.id, ["tool:requirement_list"])
    start_supervised!(ResourceFixtureServer)

    assert %{
             tools: [%{key: "tool:new_tool"}],
             resources: [%{key: "resource:" <> @exact}],
             resource_templates: [%{key: "resource_template:" <> @template}]
           } = Capabilities.catalog(ResourceFixtureServer.server([]))

    assert {:ok, []} = FastestMCP.list_tools(ResourceFixtureServer, auth(old))

    assert {:error, %FastestMCP.Error{code: :filtered}} =
             FastestMCP.call_tool(ResourceFixtureServer, "new_tool", %{}, auth(old))

    {:ok, _, exact} = MCPCredentials.issue(human, agent.id, ["resource:" <> @exact])

    {:ok, _, template} =
      MCPCredentials.issue(human, agent.id, ["resource_template:" <> @template])

    assert {:ok, [%{uri: @exact}]} = FastestMCP.list_resources(ResourceFixtureServer, auth(exact))
    assert {:ok, []} = FastestMCP.list_resource_templates(ResourceFixtureServer, auth(exact))
    assert {:ok, _contents} = FastestMCP.read_resource(ResourceFixtureServer, @exact, auth(exact))
    assert_hidden(@resolved, exact)

    assert {:ok, []} = FastestMCP.list_resources(ResourceFixtureServer, auth(template))

    assert {:ok, [%{uri_template: @template}]} =
             FastestMCP.list_resource_templates(ResourceFixtureServer, auth(template))

    assert {:ok, _contents} =
             FastestMCP.read_resource(ResourceFixtureServer, @resolved, auth(template))

    assert_hidden(@exact, template)
    assert_hidden("fixture://template-not-matching/one", template)
    assert_hidden(@exact, old)
  end

  test "publication denies registered resource and template reads even with stored grants",
       %{current_actor: human} do
    agent = insert(:multica_agent)
    keys = ["resource:" <> @exact, "resource_template:" <> @template, "prompt:fixture_prompt"]
    {:ok, _, token} = MCPCredentials.issue(human, agent.id, keys)
    start_supervised!({ResourceFixtureServer, published: []})

    assert %{tools: [], resources: [], resource_templates: []} =
             Capabilities.catalog(ResourceFixtureServer.server(published: []))

    assert {:ok, []} = FastestMCP.list_tools(ResourceFixtureServer, auth(token))
    assert {:ok, []} = FastestMCP.list_resources(ResourceFixtureServer, auth(token))
    assert {:ok, []} = FastestMCP.list_resource_templates(ResourceFixtureServer, auth(token))
    assert {:ok, []} = FastestMCP.list_prompts(ResourceFixtureServer, auth(token))
    assert_hidden(@exact, token)
    assert_hidden(@resolved, token)

    assert {:error, %FastestMCP.Error{code: :not_found}} =
             FastestMCP.render_prompt(ResourceFixtureServer, "fixture_prompt", %{}, auth(token))
  end

  test "selective publication still requires the token grant", %{current_actor: human} do
    agent = insert(:multica_agent)
    key = "resource_template:" <> @template
    {:ok, _, allowed} = MCPCredentials.issue(human, agent.id, [key])
    {:ok, _, ungranted} = MCPCredentials.issue(human, agent.id, ["resource:" <> @exact])
    start_supervised!({ResourceFixtureServer, published: [key]})

    assert {:ok, [%{uri_template: @template}]} =
             FastestMCP.list_resource_templates(ResourceFixtureServer, auth(allowed))

    assert {:ok, _} = FastestMCP.read_resource(ResourceFixtureServer, @resolved, auth(allowed))
    assert {:ok, []} = FastestMCP.list_resource_templates(ResourceFixtureServer, auth(ungranted))
    assert_hidden(@resolved, ungranted)
    assert_hidden(@exact, ungranted)
  end

  defp assert_hidden(uri, token) do
    assert {:error, %FastestMCP.Error{code: code}} =
             FastestMCP.read_resource(ResourceFixtureServer, uri, auth(token))

    assert code in [:not_found, :filtered]
  end

  defp auth(token), do: [auth_input: %{"authorization" => "Bearer " <> token}]
end
