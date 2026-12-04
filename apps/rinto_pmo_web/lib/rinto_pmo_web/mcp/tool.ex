defmodule RintoPMOWeb.MCP.Tool do
  @moduledoc """
  One tool definition and its registration on the combined MCP server.

  A tool's handler, title, description and schema stay in the module that
  implements it. `RintoPMOWeb.MCP.Toolsets` tracks the expected registry.
  """

  alias RintoPMOWeb.MCP.Toolsets

  @enforce_keys [:name, :handler, :opts]
  defstruct [:name, :handler, :opts]

  @type t :: %__MODULE__{name: String.t(), handler: fun(), opts: keyword()}

  @doc "Defines one tool."
  @spec new(String.t(), fun(), keyword()) :: t()
  def new(name, handler, opts) when is_binary(name) and is_function(handler) and is_list(opts) do
    %__MODULE__{name: name, handler: handler, opts: opts}
  end

  @doc """
  Registers the tool definitions, raising if any is missing from the registry.
  """
  @spec register(FastestMCP.Server.t(), [t()]) :: FastestMCP.Server.t()
  def register(server, tools) do
    Enum.each(tools, fn tool ->
      unless Toolsets.known?(tool.name) do
        raise ArgumentError,
              "#{inspect(tool.name)} has no entry in #{inspect(Toolsets)}; add it to a toolset"
      end
    end)

    Enum.reduce(tools, server, fn tool, server ->
      FastestMCP.add_tool(server, tool.name, tool.handler, tool.opts)
    end)
  end

  @doc "The annotations a tool that only reads carries."
  @spec read_only() :: map()
  def read_only, do: %{readOnlyHint: true, idempotentHint: true}
end
