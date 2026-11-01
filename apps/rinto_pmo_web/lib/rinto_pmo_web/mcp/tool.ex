defmodule RintoPMOWeb.MCP.Tool do
  @moduledoc """
  One tool definition, and the filtering that puts it on the right servers.

  A tool's handler, title, description and schema stay in the module that
  implements it. `RintoPMOWeb.MCP.Toolsets` decides which servers offer it; this
  module is the join between the two, so no definition has to repeat its
  assignments.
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
  Registers the definitions `toolset` offers.

  Raises when a definition has no assignment: silently leaving a tool off every
  server is the kind of mistake that is only found by the model that needed it.
  """
  @spec register(FastestMCP.Server.t(), [t()], atom()) :: FastestMCP.Server.t()
  def register(server, tools, toolset) do
    Enum.each(tools, fn tool ->
      unless Toolsets.known?(tool.name) do
        raise ArgumentError,
              "#{inspect(tool.name)} has no entry in #{inspect(Toolsets)}; add it to a toolset"
      end
    end)

    tools
    |> Enum.filter(&Toolsets.includes?(toolset, &1.name))
    |> Enum.reduce(server, fn tool, server ->
      FastestMCP.add_tool(server, tool.name, tool.handler, tool.opts)
    end)
  end

  @doc "The annotations a tool that only reads carries."
  @spec read_only() :: map()
  def read_only, do: %{readOnlyHint: true, idempotentHint: true}
end
