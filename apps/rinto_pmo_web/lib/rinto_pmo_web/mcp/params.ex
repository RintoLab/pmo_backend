defmodule RintoPMOWeb.MCP.Params do
  @moduledoc """
  Typed MCP arguments back to the strings a query string carries.

  The REST controllers parse their filters out of strings, and the MCP tools
  reuse those parsers rather than keeping a second copy that could drift. This
  is the conversion that lets them: a boolean becomes `"true"`, an integer its
  decimal spelling, and a UUID string is already one.
  """

  @spec stringify(map()) :: map()
  def stringify(params) when is_map(params) do
    Map.new(params, fn {key, value} -> {key, to_string(value)} end)
  end
end
