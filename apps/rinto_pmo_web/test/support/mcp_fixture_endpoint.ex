defmodule RintoPMOWeb.MCP.FixtureEndpoint do
  @moduledoc false
  @behaviour Plug

  alias RintoPMOWeb.Endpoint
  alias RintoPMOWeb.MCP.FixtureServer
  alias RintoPMOWeb.Plugs.CredentialIngress

  @mcp_json_limit Application.compile_env!(:rinto_pmo_web, :mcp_json_body_limit)

  @impl Plug
  def init(_opts) do
    FixtureServer.init(
      path: "/mcp",
      max_body_bytes: @mcp_json_limit,
      auth_assigns: [:mcp_authorization],
      allowed_hosts: {Application, :fetch_env!, [:rinto_pmo_web, :mcp_allowed_hosts]}
    )
  end

  @impl Plug
  def call(%{request_path: "/mcp"} = conn, opts) do
    conn
    |> CredentialIngress.call([])
    |> FixtureServer.call(opts)
  end

  def call(conn, _opts), do: Endpoint.call(conn, Endpoint.init([]))
end
