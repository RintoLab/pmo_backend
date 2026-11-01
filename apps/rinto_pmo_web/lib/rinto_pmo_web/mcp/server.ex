defmodule RintoPMOWeb.MCP.Server do
  @moduledoc """
  Rinto over the Model Context Protocol, served at `/mcp`.

  The same operations as the `rinto-pmo` CLI, for agents that call tools: the
  tools call the contexts the REST controllers call, and render with the same
  JSON views, so an answer here is the answer `/api/v1` would give.

  The workflow guides the CLI installs as skills travel through here too, as
  the `guide` tool: the server instructions list them, and a client reads one
  when it needs it. Nothing has to be installed on the client, and a guide can
  never describe a tool this server does not have -- both ship in one release.

  Handlers are remote captures so that a code reload reaches them. Changing
  which tools exist, or their schemas, still needs a restart: `server/1` runs
  once, when this process starts.
  """

  use FastestMCP.ServerModule

  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.DocumentTools
  alias RintoPMOWeb.MCP.Guides
  alias RintoPMOWeb.MCP.TaskTools

  def server(opts) do
    opts
    |> Keyword.put_new(:metadata, %{
      title: "Rinto",
      version: Application.spec(:rinto_pmo_web, :vsn) |> to_string(),
      instructions: Guides.instructions()
    })
    # A crash's message can carry a query or a path; the model gets a generic
    # one. Refusals from the domain are results, not crashes, and keep their
    # wording -- see `RintoPMOWeb.MCP.Reply`.
    |> Keyword.put_new(:mask_error_details, true)
    |> base_server()
    |> FastestMCP.add_auth(&Caller.authenticate/2)
    |> Guides.register()
    |> TaskTools.register()
    |> DocumentTools.register()
  end
end
