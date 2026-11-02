defmodule RintoPMOWeb.MCP.Servers.All do
  @moduledoc "Every tool, for a session that moves between toolsets."

  use RintoPMOWeb.MCP.ToolsetServer, toolset: :all
end
