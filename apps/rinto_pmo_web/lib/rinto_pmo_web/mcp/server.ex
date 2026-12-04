defmodule RintoPMOWeb.MCP.Server do
  @moduledoc """
  Builds the combined MCP server.

  Tools for agents, including directly editable cross-session review notes.
  They call the contexts the REST controllers call and render with the same
  JSON views, so an answer here is the answer `/api/v1` would give.

  The server at `/mcp` registers every tool and guide. Credential grants
  determine which tools a caller can discover and call.

  The `guide` tool serves the workflow guides: the server instructions list them, and a client reads one
  when it needs it. Nothing has to be installed on the client, and a guide can
  never describe a tool its server does not have -- both ship in one release.

  Handlers are remote calls, so a code reload reaches them. Changing which
  tools exist, or their schemas, still needs a restart: the definition runs
  once, when the server process starts.
  """

  alias RintoPMOWeb.MCP.ActorTools
  alias RintoPMOWeb.MCP.AttachmentTools
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.Capabilities
  alias RintoPMOWeb.MCP.DocumentTools
  alias RintoPMOWeb.MCP.Guides
  alias RintoPMOWeb.MCP.HabitPrompts
  alias RintoPMOWeb.MCP.JobTools
  alias RintoPMOWeb.MCP.KnowledgeTools
  alias RintoPMOWeb.MCP.ProjectTools
  alias RintoPMOWeb.MCP.ReferenceTools
  alias RintoPMOWeb.MCP.RequirementTools
  alias RintoPMOWeb.MCP.ReviewTools
  alias RintoPMOWeb.MCP.ScheduleTools
  alias RintoPMOWeb.MCP.SearchTools
  alias RintoPMOWeb.MCP.TaskTools
  alias RintoPMOWeb.MCP.WorksetTools

  @doc "Builds the combined registry for `RintoPMOWeb.MCP.Servers.All`."
  @spec build(module(), keyword()) :: FastestMCP.Server.t()
  def build(module, opts) do
    aliases = ReviewTools.aliases()

    opts
    |> Keyword.put_new(:metadata, %{
      title: "Rinto (all toolsets)",
      version: Application.spec(:rinto_pmo_web, :vsn) |> to_string(),
      instructions: Guides.instructions()
    })
    # A crash's message can carry a query or a path; the model gets a generic
    # one. Refusals from the domain are results, not crashes, and keep their
    # wording -- see `RintoPMOWeb.MCP.Reply`.
    |> Keyword.put_new(:mask_error_details, true)
    |> module.base_server()
    |> FastestMCP.add_auth(&Caller.authenticate/2)
    |> FastestMCP.add_transform(&Capabilities.filter(&1, &2, aliases))
    |> FastestMCP.add_middleware(&Capabilities.describe_registry/2)
    |> Guides.register()
    |> HabitPrompts.register()
    |> ActorTools.register()
    |> AttachmentTools.register()
    |> ProjectTools.register()
    |> RequirementTools.register()
    |> WorksetTools.register()
    |> ReviewTools.register()
    |> TaskTools.register()
    |> DocumentTools.register()
    |> ReferenceTools.register()
    |> SearchTools.register()
    |> ScheduleTools.register()
    |> JobTools.register()
    |> KnowledgeTools.register()
  end
end
