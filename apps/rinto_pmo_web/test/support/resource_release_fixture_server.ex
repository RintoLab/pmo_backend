defmodule RintoPMOWeb.MCP.ResourceReleaseFixtureServer do
  @moduledoc false
  use FastestMCP.ServerModule

  alias RintoPMOWeb.MCP.Server

  @impl FastestMCP.ServerModule
  def server(opts), do: Server.build(__MODULE__, opts)
end
