defmodule RintoPMOWeb.MCP.Server do
  @moduledoc """
  Builds the combined MCP server and retains the internal business definitions.

  The `/mcp` registry contains only explicitly published components. The
  existing per-request credential check still applies to those components.
  Changes to publication or definitions require a restart.
  """

  alias RintoPMOWeb.MCP.ActorTools
  alias RintoPMOWeb.MCP.AttachmentTools
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.Capabilities
  alias RintoPMOWeb.MCP.DocumentTools
  alias RintoPMOWeb.MCP.DraftBookTools
  alias RintoPMOWeb.MCP.Guides
  alias RintoPMOWeb.MCP.HabitPrompts
  alias RintoPMOWeb.MCP.JobTools
  alias RintoPMOWeb.MCP.KnowledgeTools
  alias RintoPMOWeb.MCP.Planning
  alias RintoPMOWeb.MCP.ProjectTools
  alias RintoPMOWeb.MCP.ReferenceTools
  alias RintoPMOWeb.MCP.RequirementTools
  alias RintoPMOWeb.MCP.Resources
  alias RintoPMOWeb.MCP.ReviewTools
  alias RintoPMOWeb.MCP.RevisionTools
  alias RintoPMOWeb.MCP.ScheduleTools
  alias RintoPMOWeb.MCP.SearchTools
  alias RintoPMOWeb.MCP.SkillPrompts
  alias RintoPMOWeb.MCP.SkillTools
  alias RintoPMOWeb.MCP.TaskTools
  alias RintoPMOWeb.MCP.WorksetTools

  # Exact protocol identities (not canonical token grant aliases). New definitions
  # stay private until an approved release explicitly adds their identities here.
  @published ~w(
    tool:attachment-prepare_upload tool:attachment-get_download_url
    tool:fact-list tool:fact-show tool:fact-list_candidates
    tool:fact-register tool:fact-propose_correction tool:fact-confirm tool:fact-reject
    tool:fact-bind_label tool:fact-unbind_label
    tool:habit-list tool:habit-show tool:habit-list_candidates
    tool:habit-register tool:habit-propose_correction tool:habit-confirm tool:habit-reject
    tool:habit-bind_label tool:habit-unbind_label
    tool:label-list tool:label-create tool:label-cleanup
    tool:document-list tool:document-show tool:document-create tool:document-classify
    tool:document-get_content tool:document-update_content
    tool:document-list_proposals tool:document-get_proposal tool:document-pin_proposal
    tool:document-list_backlinks tool:document-list_annotations tool:document-get_annotation
    tool:document-create_annotation tool:document-reply_annotation
    tool:draft_book-list tool:draft_book-create tool:draft_book-update
    tool:draft_book-archive tool:draft_book-restore
    tool:draft_book-document_create tool:draft_book-document_update
    tool:draft_book-prototype_create tool:draft_book-prototype_append_files
    tool:reference-resolve
    tool:requirement-list tool:requirement-create tool:requirement-update
    tool:requirement-transition tool:requirement-schedule tool:requirement-set_estimate
    tool:bind_requirement_issue
    tool:skill-create tool:skill-list tool:skill-show tool:skill-bind_label tool:skill-unbind_label
    prompt:skill-prepare
    prompt:requirement-estimate tool:planning-calibration
    resource_template:rinto://requirement/{id}
    resource_template:rinto://draft_book/{id}
    resource_template:rinto://document/{id}
    resource_template:rinto://block/{id}
    resource_template:rinto://annotation/{id}
    resource_template:rinto://proposal/{id}
    resource_template:rinto://fact/{id}
    resource_template:rinto://habit/{id}
    resource_template:rinto://skill/{id}
  )

  @doc "Builds the public registry for the combined MCP endpoint."
  @spec build(module(), keyword()) :: FastestMCP.Server.t()
  def build(module, opts) do
    {unpublished, opts} = Keyword.pop(opts, :unpublished, [])
    module |> definition(opts) |> Capabilities.publish(@published -- unpublished)
  end

  @doc false
  @spec definition(module(), keyword()) :: FastestMCP.Server.t()
  def definition(module, opts) do
    aliases = ReviewTools.aliases()

    opts
    |> Keyword.put_new(:metadata, %{
      title: "Rinto PMO",
      version: Application.spec(:rinto_pmo_web, :vsn) |> to_string()
    })
    # A crash's message can carry a query or a path; the model gets a generic
    # one. Refusals from the domain are results, not crashes, and keep their
    # wording -- see `RintoPMOWeb.MCP.Reply`.
    |> Keyword.put_new(:mask_error_details, true)
    |> module.base_server()
    |> FastestMCP.add_auth(&Caller.authenticate/2)
    |> FastestMCP.add_transform(&Capabilities.filter(&1, &2, aliases))
    |> FastestMCP.add_middleware(&Capabilities.describe_registry(&1, &2, aliases))
    |> FastestMCP.add_middleware(&Resources.route_read/2)
    |> Resources.register()
    |> Guides.register()
    |> HabitPrompts.register()
    |> SkillPrompts.register()
    |> ActorTools.register()
    |> AttachmentTools.register()
    |> ProjectTools.register()
    |> RequirementTools.register()
    |> DraftBookTools.register()
    |> WorksetTools.register()
    |> ReviewTools.register()
    |> TaskTools.register()
    |> DocumentTools.register()
    |> ReferenceTools.register()
    |> SearchTools.register()
    |> ScheduleTools.register()
    |> Planning.register()
    |> JobTools.register()
    |> KnowledgeTools.register()
    |> RevisionTools.register()
    |> SkillTools.register()
  end
end
