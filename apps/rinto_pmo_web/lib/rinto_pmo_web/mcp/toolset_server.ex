defmodule RintoPMOWeb.MCP.ToolsetServer do
  @moduledoc """
  Defines one MCP server module for a toolset.

  `use RintoPMOWeb.MCP.ToolsetServer, toolset: :dev` produces a
  `FastestMCP.ServerModule` whose definition comes from
  `RintoPMOWeb.MCP.Server.build/3`. The module name is the server's name, and
  the router forwards an address to it.
  """

  defmacro __using__(opts) do
    toolset = Keyword.fetch!(opts, :toolset)

    quote do
      alias RintoPMOWeb.MCP.Server

      use FastestMCP.ServerModule

      @impl FastestMCP.ServerModule
      def server(opts) do
        Server.build(__MODULE__, unquote(toolset), opts)
      end
    end
  end
end
