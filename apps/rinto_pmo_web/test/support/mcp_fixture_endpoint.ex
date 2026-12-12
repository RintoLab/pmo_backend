defmodule RintoPMOWeb.MCP.FixtureEndpoint do
  @moduledoc false
  @behaviour Plug

  alias RintoPMOWeb.Endpoint
  alias RintoPMOWeb.MCP.FixtureServer
  alias RintoPMOWeb.Plugs.CredentialIngress

  @mcp_json_limit Application.compile_env!(:rinto_pmo_web, :mcp_json_body_limit)

  @impl Plug
  def init(opts) do
    server = Keyword.get(opts, :server, FixtureServer)

    {server,
     server.init(
       path: "/mcp",
       max_body_bytes: Keyword.get(opts, :max_body_bytes, @mcp_json_limit),
       auth_assigns: [:mcp_authorization],
       allowed_hosts: {Application, :fetch_env!, [:rinto_pmo_web, :mcp_allowed_hosts]}
     )}
  end

  @impl Plug
  def call(%{request_path: "/mcp"} = conn, {server, opts}) do
    conn
    |> CredentialIngress.call([])
    |> server.call(opts)
  end

  def call(conn, _opts), do: Endpoint.call(conn, Endpoint.init([]))
end
