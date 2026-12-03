defmodule RintoPMOWeb.MCP.Server do
  @moduledoc """
  Builds one of the MCP servers Rinto offers.

  Tools for agents, including directly editable cross-session review notes.
  They call the contexts the REST controllers call and render with the same
  JSON views, so an answer here is the answer `/api/v1` would give.

  There is one server per toolset -- architect, product manager, developer --
  and one combined server. They differ only in which tools and guides they
  register (`RintoPMOWeb.MCP.Toolsets`); everything else, including the
  authenticator, is this module. Each address is a separate MCP server to a
  client: its own handshake, its own tool list, its own instructions.

  The `guide` tool serves the workflow guides: the server instructions list them, and a client reads one
  when it needs it. Nothing has to be installed on the client, and a guide can
  never describe a tool its server does not have -- both ship in one release.

  Handlers are remote calls, so a code reload reaches them. Changing which
  tools exist, or their schemas, still needs a restart: the definition runs
  once, when the server process starts.
  """

  alias RintoPMOWeb.MCP.ActorTools
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.Capabilities
  alias RintoPMOWeb.MCP.DocumentTools
  alias RintoPMOWeb.MCP.Guides
  alias RintoPMOWeb.MCP.HabitPrompts
  alias RintoPMOWeb.MCP.JobTools
  alias RintoPMOWeb.MCP.KnowledgeTools
  alias RintoPMOWeb.MCP.ProjectTools
  alias RintoPMOWeb.MCP.RequirementTools
  alias RintoPMOWeb.MCP.ReviewTools
  alias RintoPMOWeb.MCP.ScheduleTools
  alias RintoPMOWeb.MCP.SearchTools
  alias RintoPMOWeb.MCP.TaskTools
  alias RintoPMOWeb.MCP.Toolsets
  alias RintoPMOWeb.MCP.WorksetTools

  @doc "The definition of the server a `RintoPMOWeb.MCP.ToolsetServer` module serves."
  @spec build(module(), atom(), keyword()) :: FastestMCP.Server.t()
  def build(module, toolset, opts) do
    aliases = ReviewTools.aliases()

    opts
    |> Keyword.put_new(:metadata, %{
      title: "Rinto (#{Toolsets.label(toolset)})",
      version: Application.spec(:rinto_pmo_web, :vsn) |> to_string(),
      instructions: Guides.instructions(toolset)
    })
    # A crash's message can carry a query or a path; the model gets a generic
    # one. Refusals from the domain are results, not crashes, and keep their
    # wording -- see `RintoPMOWeb.MCP.Reply`.
    |> Keyword.put_new(:mask_error_details, true)
    |> module.base_server()
    |> FastestMCP.add_auth(&Caller.authenticate/2)
    |> FastestMCP.add_transform(&Capabilities.filter(&1, &2, aliases))
    |> FastestMCP.add_middleware(&Capabilities.describe_registry/2)
    |> Guides.register(toolset)
    |> HabitPrompts.register()
    |> ActorTools.register(toolset)
    |> ProjectTools.register(toolset)
    |> RequirementTools.register(toolset)
    |> WorksetTools.register(toolset)
    |> ReviewTools.register(toolset)
    |> TaskTools.register(toolset)
    |> DocumentTools.register(toolset)
    |> SearchTools.register(toolset)
    |> ScheduleTools.register(toolset)
    |> JobTools.register(toolset)
    |> KnowledgeTools.register(toolset)
  end
end
