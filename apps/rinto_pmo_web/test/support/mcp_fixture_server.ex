defmodule RintoPMOWeb.MCP.FixtureServer do
  @moduledoc false
  use FastestMCP.ServerModule

  alias RintoPMOWeb.MCP.{Guides, Server}

  # Only compiled in test. Exercise the retained handlers and credential checks
  # without changing the publication policy of the application server.
  @impl FastestMCP.ServerModule
  def server(opts) do
    opts = Keyword.put_new(opts, :metadata, %{instructions: Guides.instructions()})
    Server.definition(__MODULE__, opts)
  end
end
