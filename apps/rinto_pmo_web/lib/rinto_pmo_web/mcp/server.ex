defmodule RintoPMOWeb.MCP.Server do
  @moduledoc """
  Builds the combined MCP server and retains the internal business definitions.

  The `/mcp` registry contains only explicitly published components. The
  existing per-request credential check still applies to those components.
  Changes to publication or definitions require a restart.
  """

  alias RintoPMOWeb.MCP.AttachmentTools
  alias RintoPMOWeb.MCP.BusinessSearchTool
  alias RintoPMOWeb.MCP.Caller
  alias RintoPMOWeb.MCP.Capabilities
  alias RintoPMOWeb.MCP.CaseTools
  alias RintoPMOWeb.MCP.DocumentTools
  alias RintoPMOWeb.MCP.DraftBookTools
  alias RintoPMOWeb.MCP.HabitPrompts
  alias RintoPMOWeb.MCP.KnowledgeDiscussionTools
  alias RintoPMOWeb.MCP.KnowledgeTools
  alias RintoPMOWeb.MCP.Planning
  alias RintoPMOWeb.MCP.PropertyTools
  alias RintoPMOWeb.MCP.ReferenceTools
  alias RintoPMOWeb.MCP.RequirementTools
  alias RintoPMOWeb.MCP.Resources
  alias RintoPMOWeb.MCP.RevisionTools

  # Exact protocol identities (not canonical token grant aliases). New definitions
  # stay private until an approved release explicitly adds their identities here.
  @published ~w(
    tool:attachment-prepare_upload tool:attachment-get_download_url
    tool:fact-list tool:fact-show
    tool:fact-list_annotations tool:fact-create_annotation tool:fact-reply_annotation
    tool:fact-register tool:fact-propose_correction tool:fact-confirm tool:fact-reject
    tool:fact-bind_label tool:fact-unbind_label
    tool:habit-list tool:habit-show
    tool:habit-list_annotations tool:habit-create_annotation tool:habit-reply_annotation
    tool:habit-register tool:habit-propose_correction tool:habit-confirm tool:habit-reject
    tool:habit-bind_label tool:habit-unbind_label
    tool:case-list tool:case-search tool:case-show tool:case-list_revisions tool:case-get_revision
    tool:case-register tool:case-update tool:case-link_fact tool:case-unlink_fact
    tool:case-link_habit tool:case-unlink_habit tool:case-bind_label tool:case-unbind_label
    tool:case-void tool:case-unvoid resource_template:rinto://case/{id}
    tool:label-list tool:property-list tool:property-write
    tool:document-list tool:document-show tool:document-create tool:document-classify
    tool:document-get_content tool:document-update_content
    tool:document-list_proposals tool:document-get_proposal tool:document-pin_proposal
    tool:document-list_backlinks tool:document-list_annotations tool:document-get_annotation
    tool:document-create_annotation tool:document-reply_annotation
    tool:document-bind_label tool:document-unbind_label tool:document-get_labels
    tool:document-list_categories tool:document-set_category tool:document-list_revisions tool:document-search
    tool:draft_book-list tool:draft_book-create tool:draft_book-update
    tool:draft_book-archive tool:draft_book-restore
    tool:draft_book-list_documents
    tool:draft_book-document_create tool:draft_book-document_update tool:draft_book-show_document
    tool:draft_book-list_revisions tool:draft_book-get_revision tool:draft_book-list_annotations
    tool:draft_book-create_annotation tool:draft_book-reply_annotation
    tool:draft_book-prototype_create tool:draft_book-prototype_append_files
    tool:link-convert tool:business-search
    tool:requirement-list tool:requirement-create tool:requirement-update
    tool:requirement-list_revisions tool:requirement-get_revision tool:requirement-list_annotations
    tool:requirement-create_annotation tool:requirement-reply_annotation
    tool:requirement-transition tool:requirement-schedule tool:requirement-set_estimate
    tool:requirement-bind_multica_issue
    prompt:requirement-estimate tool:planning-calibration
    resource_template:rinto://requirement/{id}
    resource_template:rinto://draft_book/{id}
    resource_template:rinto://document/{id}
    resource_template:rinto://block/{id}
    resource_template:rinto://annotation/{id}
    resource_template:rinto://proposal/{id}
    resource_template:rinto://fact/{id}
    resource_template:rinto://habit/{id}
  )

  @published_permissions ~w(
    permission:draft_book-document_label_bind
    permission:draft_book-document_label_unbind
    permission:fact-document_label_bind
    permission:fact-document_label_unbind
    permission:habit-document_label_bind
    permission:habit-document_label_unbind
    permission:requirement-document_label_bind
    permission:requirement-document_label_unbind
    permission:case-document_label_bind
    permission:case-document_label_unbind
  )

  @doc "Builds the public registry for the combined MCP endpoint."
  @spec build(module(), keyword()) :: FastestMCP.Server.t()
  def build(module, opts) do
    {unpublished, opts} = Keyword.pop(opts, :unpublished, [])

    module
    |> definition(opts)
    |> Capabilities.publish(@published -- unpublished)
    |> Capabilities.publish_permissions(@published_permissions -- unpublished)
  end

  @doc false
  @spec definition(module(), keyword()) :: FastestMCP.Server.t()
  def definition(module, opts) do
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
    |> FastestMCP.add_transform(&Capabilities.filter/2)
    |> FastestMCP.add_middleware(&Capabilities.describe_registry/2)
    |> FastestMCP.add_middleware(&Resources.route_read/2)
    |> Resources.register()
    |> HabitPrompts.register()
    |> AttachmentTools.register()
    |> RequirementTools.register()
    |> DraftBookTools.register()
    |> DocumentTools.register()
    |> ReferenceTools.register()
    |> Planning.register()
    |> KnowledgeTools.register()
    |> PropertyTools.register()
    |> RevisionTools.register()
    |> KnowledgeDiscussionTools.register()
    |> BusinessSearchTool.register()
    |> CaseTools.register()
  end
end
