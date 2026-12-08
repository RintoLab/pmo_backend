defmodule RintoPMOWeb.MCP.Toolsets do
  @moduledoc """
  Tool classification and registry for the combined MCP server at `/mcp`.

  The combined server definition includes the union of all toolsets. These
  categories organize the implementation, not public exposure or token grants.

  Each tool's definition lives beside its implementation. This table keeps
  tool membership and the guide text in sync. Tests check that every defined
  tool appears here and that every name here has a definition.
  """

  @toolsets [:architect, :pm, :dev, :all]

  @common ~w(
    guide
    actor_list
    attachment-prepare_upload attachment-get_download_url
    project_list project_show
    requirement-list requirement_show bind_requirement_issue requirement_tracking requirement_status_log
    draft_book-list draft_book-create draft_book-update draft_book-archive draft_book-restore
    draft_book-document_create draft_book-document_update
    draft_book-prototype_create draft_book-prototype_append_files
    workset_list workset_show workset_create workset_update workset_archive workset_restore
    workset_document_list workset_document_show workset_document_create workset_document_update
    workset_document_revisions workset_document_revision
    review_list review_show review_create review_update review_archive review_restore
    review_document_list review_document_show review_document_create review_document_update
    review_document_revisions review_document_revision
    task_list task_show task_stats
    document-list document-show document-list_backlinks document-list_annotations document-get_annotation document-get_content
    reference-resolve reference_read
    search schedule
    habit_register habit_list habit_show habit_skill_read habit_archive habit_update habit_confirm habit_search
    label_list label_create label_cleanup
    label-list label-create label-cleanup
    habit_label_list habit_label_bind habit_label_unbind
    skill_label_list skill_label_bind skill_label_unbind
    fact_label_list fact_label_bind fact_label_unbind
    skill_submit skill_update skill_confirm skill_review_source skill_list skill_show
    skill-create skill-list skill-show skill-bind_label skill-unbind_label
    fact_register fact_list fact_show fact_search fact_skill_read fact_propose_correction
    fact_confirm fact_archive fact_retry_embedding
    fact-list fact-show fact-list_candidates fact-register fact-propose_correction
    fact-confirm fact-reject fact-bind_label fact-unbind_label
    habit-list habit-show habit-list_candidates habit-register habit-propose_correction
    habit-confirm habit-reject habit-bind_label habit-unbind_label
  )

  @architect @common ++
               ~w(
                 document-create document-classify document-list_proposals document-get_proposal
                 document-create_annotation document-reply_annotation document-update_content document-pin_proposal
                 requirement-create requirement-update job_show
                 task_create task_update task_sync
               )

  @pm @common ++
        ~w(
          document-create document-classify document-list_proposals document-get_proposal
          document-create_annotation document-reply_annotation document-update_content document-pin_proposal
          requirement-create requirement-update requirement-transition job_show
          requirement-set_estimate requirement-schedule
          history calibration planning-calibration
          task_create task_update task_sync task_assign task_cancel
          task_reopen task_delete
        )

  @dev @common ++
         ~w(
           document-create_annotation document-reply_annotation
           requirement-update
           task_claim task_release task_start task_complete task_cancel task_reopen
         )

  @focused %{architect: @architect, pm: @pm, dev: @dev}

  @doc "Every toolset name, the combined one included."
  @spec toolsets() :: [atom()]
  def toolsets, do: @toolsets

  @doc "The sorted tool names in a category, or in the combined registry."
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

  @doc "Whether the combined registry includes a tool with this name."
  @spec known?(String.t()) :: boolean()
  def known?(name), do: name in names(:all)
end
