defmodule RintoPMOWeb.MCP.Servers.All do
  @moduledoc "The combined PMO MCP server at `/mcp`."

  use FastestMCP.ServerModule

  alias RintoPMOWeb.MCP.Server

  @impl FastestMCP.ServerModule
  def server(opts), do: Server.build(__MODULE__, opts)
end
