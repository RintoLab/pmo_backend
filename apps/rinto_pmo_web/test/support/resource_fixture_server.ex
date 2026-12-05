defmodule RintoPMOWeb.MCP.ResourceFixtureServer do
  @moduledoc false
  use FastestMCP.ServerModule

  alias RintoPMOWeb.MCP.{Caller, Capabilities}

  @impl FastestMCP.ServerModule
  def server(opts) do
    {published, opts} = Keyword.pop(opts, :published, :fixture)
    server = define(opts)
    if published == :fixture, do: server, else: Capabilities.publish(server, published)
  end

  defp define(opts) do
    opts
    |> base_server()
    |> FastestMCP.add_auth(&Caller.authenticate/2)
    |> FastestMCP.add_transform(&Capabilities.filter(&1, &2, %{}))
    |> FastestMCP.add_middleware(&Capabilities.describe_registry(&1, &2, %{}))
    |> FastestMCP.add_tool("new_tool", fn _, _ -> "new tool" end)
    |> FastestMCP.add_prompt("fixture_prompt", fn _ -> "explicitly granted prompt" end)
    |> FastestMCP.add_resource("fixture://exact", fn _, _ -> "exact contents" end)
    |> FastestMCP.add_resource_template("fixture://template/{id}", fn %{"id" => id}, _ -> id end)
  end
end
