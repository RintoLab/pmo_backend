defmodule RintoPMOWeb.MCP.Toolsets do
  @moduledoc """
  Which tools each MCP server offers.

  A toolset is focus, not permission: every server intersects its registry
  with the caller's own credential grants. `/mcp/all` is the combined registry.

  This table is the single place an assignment is written down. Each tool's
  definition lives beside the code that implements it; which servers register
  it is decided here, so `RintoPMOWeb.MCP.Guides` can also say which tools a
  guide's server actually has. A test checks that every defined tool appears
  here and that every name here has a definition, because a tool missing from
  this table would be invisible on every server and nothing else would notice.
  """

  @toolsets [:architect, :pm, :dev, :all]

  @common ~w(
    guide
    actor_list
    project_list project_show
    requirement_list requirement_show
    workset_list workset_show workset_create workset_update workset_archive workset_restore
    workset_document_list workset_document_show workset_document_create workset_document_update
    workset_document_revisions workset_document_revision
    review_list review_show review_create review_update review_archive review_restore
    review_document_list review_document_show review_document_create review_document_update
    review_document_revisions review_document_revision
    task_list task_show task_stats
    doc_list doc_show doc_backlinks doc_annotations doc_annotation
    search schedule
    habit_register habit_list habit_show habit_skill_read habit_archive habit_update habit_confirm habit_search
    label_list label_create label_cleanup
    habit_label_list habit_label_bind habit_label_unbind
    skill_label_list skill_label_bind skill_label_unbind
    fact_label_list fact_label_bind fact_label_unbind
    skill_submit skill_update skill_confirm skill_review_source skill_list skill_show
    fact_register fact_list fact_show fact_search fact_skill_read fact_propose_correction
    fact_confirm fact_archive fact_retry_embedding
  )

  @architect @common ++
               ~w(
                 doc_create doc_classify doc_propose doc_proposals doc_proposal
                 doc_contentions doc_annotate doc_annotation_reply
                 requirement_create requirement_update job_show
                 task_create task_update task_sync
               )

  @pm @common ++
        ~w(
          doc_create doc_classify doc_propose doc_proposals doc_proposal
          doc_contentions doc_annotate doc_annotation_reply
          requirement_create requirement_update job_show
          history calibration
          task_create task_update task_sync task_assign task_cancel
          task_reopen task_delete
        )

  @dev @common ++
         ~w(
           doc_annotate doc_annotation_reply
           requirement_update
           task_claim task_release task_start task_complete task_cancel task_reopen
         )

  @focused %{architect: @architect, pm: @pm, dev: @dev}

  @doc "Every toolset name, the combined one included."
  @spec toolsets() :: [atom()]
  def toolsets, do: @toolsets

  @doc "The tool names one server registers, sorted."
  @spec names(atom()) :: [String.t()]
  def names(:all) do
    @focused
    |> Map.values()
    |> Enum.concat()
    |> Enum.uniq()
    |> Enum.sort()
  end

  def names(toolset) when toolset in [:architect, :pm, :dev],
    do: @focused |> Map.fetch!(toolset) |> Enum.sort()

  @doc "Whether `toolset` offers the tool called `name`."
  @spec includes?(atom(), String.t()) :: boolean()
  def includes?(:all, name), do: name in names(:all)
  def includes?(toolset, name), do: name in names(toolset)

  @doc "Whether any server offers a tool with this name."
  @spec known?(String.t()) :: boolean()
  def known?(name), do: name in names(:all)

  @doc "The path the server for `toolset` answers on."
  @spec path(atom()) :: String.t()
  def path(toolset), do: "/mcp/#{toolset}"

  @doc "The server module for `toolset`."
  @spec server(atom()) :: module()
  def server(:architect), do: RintoPMOWeb.MCP.Servers.Architect
  def server(:pm), do: RintoPMOWeb.MCP.Servers.ProductManager
  def server(:dev), do: RintoPMOWeb.MCP.Servers.Developer
  def server(:all), do: RintoPMOWeb.MCP.Servers.All

  @doc "How the toolset is named to a client."
  @spec label(atom()) :: String.t()
  def label(:architect), do: "architect"
  def label(:pm), do: "product manager"
  def label(:dev), do: "developer"
  def label(:all), do: "all toolsets"
end
