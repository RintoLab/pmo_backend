defmodule RintoPMOWeb.MCP.Toolsets do
  @moduledoc """
  Tool classification and registry for the combined MCP server at `/mcp`.

  The combined server definition includes the union of all toolsets. These
  categories organize the implementation, not public exposure or token grants.

  Each tool's definition lives beside its implementation. This table keeps
  tool membership in sync. Tests check that every defined
  tool appears here and that every name here has a definition.
  """

  @toolsets [:architect, :pm, :dev, :all]

  @common ~w(
    attachment-prepare_upload attachment-get_download_url
    requirement-list requirement-bind_multica_issue
    requirement-list_revisions requirement-get_revision requirement-list_annotations
    draft_book-list draft_book-create draft_book-update draft_book-archive draft_book-restore
    draft_book-document_create draft_book-document_update draft_book-show_document
    draft_book-list_revisions draft_book-get_revision draft_book-list_annotations
    draft_book-prototype_create draft_book-prototype_append_files
    document-list document-show document-list_backlinks document-list_annotations document-get_annotation document-get_content
    document-bind_label document-unbind_label
    document-list_categories document-list_revisions document-search document-set_category
    link-convert business-search
    label-list property-list property-write
    skill-create skill-list skill-show skill-export skill-bind_label skill-unbind_label
    fact-list fact-show fact-list_annotations fact-register fact-propose_correction
    fact-confirm fact-reject fact-bind_label fact-unbind_label
    habit-list habit-show habit-list_annotations habit-register habit-propose_correction
    habit-confirm habit-reject habit-bind_label habit-unbind_label
    case-list case-search case-show case-list_revisions case-get_revision
    case-register case-update case-link_fact case-unlink_fact case-link_habit case-unlink_habit
    case-bind_label case-unbind_label case-void case-unvoid
  )

  @discussion_write ~w(draft_book-create_annotation draft_book-reply_annotation
    requirement-create_annotation requirement-reply_annotation
    fact-create_annotation fact-reply_annotation habit-create_annotation habit-reply_annotation)

  @architect @common ++
               @discussion_write ++
               ~w(
                 document-create document-classify document-list_proposals document-get_proposal
                 document-create_annotation document-reply_annotation document-update_content document-pin_proposal
                 requirement-create requirement-update
               )

  @pm @common ++
        @discussion_write ++
        ~w(
          document-create document-classify document-list_proposals document-get_proposal
          document-create_annotation document-reply_annotation document-update_content document-pin_proposal
          requirement-create requirement-update requirement-transition
          requirement-set_estimate requirement-schedule
          planning-calibration
        )

  @dev @common ++
         @discussion_write ++
         ~w(
           document-create_annotation document-reply_annotation
           requirement-update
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
