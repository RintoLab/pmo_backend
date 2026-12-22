defmodule RintoPMOWeb.MCPHelpers do
  @moduledoc """
  Calling an MCP tool the way a client does, for tests.

  Callers authenticate with an explicitly granted test agent token. A refusal is a result
  the model reads, so `refusal!/1` returns its text rather than raising.
  """

  alias FastestMCP.Tools.Result
  alias RintoPMO.MCPCredentials
  alias RintoPMO.MCPCredentials.Credential
  alias RintoPMOWeb.MCP.{Capabilities, FixtureServer}

  defmacro __using__(options) do
    quote do
      use RintoPMOWeb.ConnCase, unquote(options)

      setup %{conn: conn, current_actor: human} do
        agent = insert(:multica_agent)
        keys = RintoPMOWeb.MCPHelpers.fixture_keys()
        {:ok, _credential, token} = RintoPMOWeb.MCPHelpers.issue(human, agent.id, keys)
        Process.put({RintoPMOWeb.MCPHelpers, :token}, token)

        {:ok,
         conn: RintoPMOWeb.MCPHelpers.mcp_authenticate(conn),
         current_actor: agent,
         human_actor: human}
      end
    end
  end

  # Fixtures also model unpublished and historical keys which cannot be
  # submitted to either management contract.
  def issue(manager, actor_id, keys) do
    token = "pmo_mcp_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    row =
      RintoPMO.Repo.insert!(
        %Credential{
          actor_id: actor_id,
          issued_by_id: manager.id,
          digest: :crypto.hash(:sha256, token),
          capability_keys: Enum.sort(keys)
        },
        log: false,
        telemetry_event: nil
      )

    {:ok, %{row | digest: nil}, token}
  end

  def fixture_keys do
    server = FixtureServer.server([])
    catalog = Capabilities.catalog(server)
    Enum.map(catalog.tools ++ catalog.prompts ++ catalog.resource_templates, & &1.key)
  end

  def mcp_authenticate(conn) do
    Plug.Conn.put_req_header(conn, "authorization", caller()["authorization"])
  end

  @doc "The input a client sends: the token, with an optional historical header for compatibility tests."
  def caller(conversation_id \\ nil) do
    headers =
      if conversation_id, do: %{"x-rinto-conversation-id" => conversation_id}, else: %{}

    token = Process.get({__MODULE__, :token}) || raise "missing MCP test credential"

    %{
      "authorization" => "Bearer #{token}",
      "headers" => headers
    }
  end

  @doc false
  def legacy_audit do
    %{"authorization" => "Bearer " <> token} = caller()
    {:ok, %{actor: actor}} = MCPCredentials.authenticate(token)
    %{actor_id: actor.id, channel: "mcp"}
  end

  @doc "Calls a tool on one server in process."
  def call(server, tool, args, auth_input \\ caller()) do
    FastestMCP.call_tool(server, tool, args, auth_input: auth_input)
  end

  @doc "The text of an error result."
  def refusal!({:ok, %Result{is_error: true, content: content}}), do: text(content)

  defp text([%{type: "text", text: text}]), do: text
  defp text([%{"type" => "text", "text" => text}]), do: text
  defp text(text) when is_binary(text), do: text
end
