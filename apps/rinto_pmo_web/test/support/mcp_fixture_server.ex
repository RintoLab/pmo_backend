defmodule RintoPMOWeb.MCP.FixtureServer do
  @moduledoc false
  use FastestMCP.ServerModule

  alias RintoPMOWeb.MCP.Server

  # Only compiled in test. Exercise the retained handlers and credential checks
  # without changing the publication policy of the application server.
  @impl FastestMCP.ServerModule
  def server(opts) do
    Server.definition(__MODULE__, opts)
  end
end
