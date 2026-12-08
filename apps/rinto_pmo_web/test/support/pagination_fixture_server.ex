defmodule RintoPMOWeb.MCP.PaginationFixtureServer do
  @moduledoc false
  use FastestMCP.ServerModule

  alias RintoPMOWeb.MCP.Server

  @impl FastestMCP.ServerModule
  def server(opts) do
    {names, opts} = Keyword.pop!(opts, :fixture_tool_names)

    # FastestMCP's wire page size is not client-configurable. Extend only the
    # test registry so discovery crosses the wire boundary with real grants.
    Enum.reduce(names, Server.build(__MODULE__, opts), fn name, server ->
      FastestMCP.add_tool(server, name, fn _args -> "Fixture" end)
    end)
  end
end
