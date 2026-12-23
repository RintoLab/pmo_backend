defmodule RintoPMOWeb.ErrorJSON do
  @moduledoc false

  @errors %{
    property_name_conflict: {409, "Property name already exists."},
    property_version_conflict: {409, "Property version changed."},
    incomplete_option_set: {422, "Include every existing option."},
    property_option_mismatch: {422, "Unknown option for this property."},
    bad_request: {400, "The request is invalid."},
    chat_invalid_request:
      {422, "The chat request, submission ID, or resource references are invalid."},
    chat_unauthorized: {502, "Multica rejected the configured chat credential."},
    chat_forbidden: {403, "Multica denied access to this operation."},
    chat_session_not_found: {404, "The Multica chat session no longer exists."},
    chat_archived: {409, "The Multica chat session is archived and cannot receive messages."},
    chat_rejected: {422, "Multica rejected the chat request."},
    chat_conflict:
      {409, "Multica refused the chat request because it conflicts with its current state."},
    chat_not_configured: {503, "The server has no usable Multica chat configuration."},
    chat_timeout: {504, "The Multica chat request timed out."},
    chat_unavailable: {503, "Multica chat is temporarily unavailable."},
    chat_image_storage_unavailable: {503, "Chat image upload credentials are unavailable."},
    chat_image_not_ready: {409, "A chat image is unavailable or expired."},
    chat_image_invalid:
      {422, "The uploaded content is not a supported image within the pixel limit."},
    chat_image_snapshot_unavailable: {503, "The chat image could not be safely prepared."},
    chat_image_binding_unavailable: {503, "The chat images could not be bound."},
    chat_unexpected_response: {502, "Multica returned an unexpected chat response."},
    unauthorized: {401, "The request carries no valid actor token."},
    forbidden: {403, "The caller is not allowed to perform this action."},
    case_revision_conflict: {409, "The Case revision has changed."},
    case_impact_changed: {409, "The Case deletion impact has changed."},
    case_knowledge_conflict: {409, "The knowledge record cannot be linked in its current state."},
    case_content_unavailable: {503, "Case content is temporarily unavailable."},
    invalid_mcp_token_request: {422, "Send a valid MCP credential issue request as JSON."},
    invalid_mcp_token_update_request:
      {422, "Send a valid MCP credential replacement request as JSON."},
    grant_target_unavailable: {409, "The target credential is unavailable."},
    grant_conflict: {409, "The credential or its grants have changed."},
    grant_blocked: {409, "This credential cannot be edited with this request."},
    catalog_changed: {409, "The grant catalog has changed."},
    completion_disabled: {409, "Grant completion is disabled."},
    invalid_completion: {422, "The proposed grants do not complete this agent credential."},
    invalid_capability_keys:
      {422, "Select distinct keys from the current MCP capability catalog."},
    ineligible_actor: {422, "Select an enabled, unarchived PMO actor."},
    mcp_token_store_unavailable: {503, "MCP token management is temporarily unavailable."},
    # Told apart from a wrong token deliberately. Both describe an operator's
    # problem rather than a caller's, and neither gives anything away: a server
    # with no token configured, and one with no person to be, have nothing in
    # them to protect.
    token_not_configured:
      {401, "The server was started without RINTO_TOKEN, so it can answer nothing."},
    human_actor_missing:
      {401, "This installation has no human actor. Run `mix rinto.actors.setup_human`."},
    # Authenticated, and refused anyway. This task-specific refusal is
    # one on purpose: every other refusal here is about the request or the state
    # of a thing, while this one is about who is asking. Told apart from
    # `task_already_claimed` because they answer differently -- losing a race
    # means pick another task, and this means the id was wrong or the work was
    # never yours to move.
    fact_index_updating: {503, "The current fact index is updating. Try again shortly."},
    habit_index_updating: {503, "The current habit index is updating. Try again shortly."},
    knowledge_content_conflict:
      {409, "The content has changed. Read the current version and retry."},
    knowledge_agent_required: {403, "Creation requires an eligible agent's MCP credential."},
    skill_artifact_conflict: {409, "The artifact is already registered with different sources."},
    admission_unavailable: {503, "The change could not be recorded. Try again shortly."},
    request_id_conflict: {409, "This request ID is already used with different parameters."},
    ineligible_exploration_actor: {422, "Select an active Multica agent for exploration."},
    requirement_version_conflict:
      {409, "Read the current requirement status sequence before retrying."},
    requirement_read_only: {409, "Archived requirements are read-only."},
    requirement_not_leaf: {422, "Only leaves have independent estimates."},
    schedule_no_capacity: {422, "No complete schedule slot was found within 52 weeks."},
    invalid_requirement_transition: {422, "This requirement transition is not allowed."},
    invalid_requirement_estimate:
      {422,
       "Send all five fields: ordered non-negative integer minutes, Fibonacci difficulty, and integer complexity (1–5)."},
    fact_revision_conflict: {409, "The fact no longer has the expected current revision."},
    fact_archived: {409, "The fact has been archived."},
    habit_archived: {409, "The habit has been archived."},
    habit_revision_conflict: {409, "The habit no longer has the expected current revision."},
    skill_revision_conflict: {409, "The skill no longer has the expected current revision."},
    skill_source_conflict:
      {409, "The skill's source versions or confirmed coverage do not match."},
    skill_too_large: {422, "The complete temporary skill exceeds the transfer budget."},
    knowledge_result_too_large:
      {422, "The complete result exceeds the transfer budget. Narrow the filters."},
    task_not_yours: {403, "The task is assigned to someone else."},
    not_found: {404, "The requested resource was not found."},
    not_convertible: {422, "This input cannot identify one supported PMO resource without loss."},
    invalid_link_address:
      {422,
       "Provide a canonical rinto:// URI, a local stable /r/ HTTPS URL, or an exact PMO page URL."},
    unsupported_link_type:
      {422,
       "This type does not support stable links. Supported types: draft_book, requirement, document, block, annotation, proposal."},
    reference_origin_not_configured: {503, "The PMO frontend HTTPS origin is not configured."},
    image_too_large: {413, "The image exceeds the size accepted for inline use."},
    unsupported_image: {415, "The file is not an image format that can be sent to a model."},
    task_sync_conflict:
      {409, "Task synchronization conflicts with existing work. No tasks were changed."},
    stale_document: {409, "Read the current revision and rebase your changes before retrying."},
    working_copy_conflict: {409, "Read your current working copy before saving again."},
    intent_required: {422, "Read the document and send the required write preconditions."},
    document_scope_conflict:
      {409, "The document's ownership binding has changed. Re-read before editing."},
    publish_mode_conflict: {409, "Re-read the document's current publication mode."},
    publication_preview_changed:
      {409, "Review the current publication preview before confirming."},
    unpublished_changes: {409, "Unpublished work must be resolved before this action."},
    duplicate_document_category: {409, "A document category with this name already exists."},
    document_category_in_use: {409, "A document still uses this category."},
    search_unavailable: {503, "Search inference is temporarily unavailable."},
    proposal_publication_requires_formal:
      {409, "Only formal documents have proposals to publish."},
    proposal_expired: {409, "This proposal has changed or expired. Refresh the review."},
    document_read_only: {409, "This document cannot be edited in its current state."},
    human_publication_required: {403, "Only the installation owner can publish formal changes."},
    stale_requirement_body:
      {409, "The requirement body changed. Read the current body before editing."},
    legacy_content_not_connected: {422, "This older content has no dedicated body history."},
    requirement_discussion_closed: {409, "Reopen this discussion before replying."},
    stale_review_document:
      {409, "The workset document has changed. Read the latest version before saving again."},
    review_archived: {409, "The workset is archived. Restore it before making changes."},
    content_preview_required: {422, "Review the normalized content before saving."},
    draft_book_discussion_unsupported:
      {422, "This older draft does not support version-bound discussion."},
    draft_book_discussion_closed: {409, "Reopen this discussion before replying."},
    draft_book_attachment_unsupported:
      {422, "This older draft does not support dedicated attachment uploads."},
    search_changed: {409, "The search results changed. Restart at the first page."},
    knowledge_read_changed: {409, "The knowledge snapshot changed. Read it again."},
    knowledge_discussion_closed: {409, "Reopen the discussion before replying."},
    content_read_changed: {409, "Current content changed. Start again from its first page."},
    content_result_too_large: {422, "Read complete current content with page=content."},
    content_integrity_error: {500, "The requested content could not be read consistently."},
    invalid_prototype_bundle:
      {422, "Send a nonempty files array with relative paths and base64 content."},
    unsupported_prototype_media_type: {415, "Upload prototype bundles as application/json."},
    prototype_too_large:
      {413, "The prototype file, bundle or workset exceeds its storage limit."},
    prototype_path_conflict:
      {409, "A file path is already used by a file or directory in this prototype."},
    prototype_not_ready: {409, "Upload the prototype's HTML entry before opening it."},
    prototype_preview_unavailable: {503, "No isolated prototype preview origin is available."},
    task_state_conflict: {409, "The task is no longer in the expected state."},
    # Losing a claim race is not a validation failure and not a retry: the task
    # has an owner now, and the answer is to pick a different one.
    task_already_claimed: {409, "The task has already been claimed by someone else."},
    dependency_cycle: {409, "The task dependency would create a cycle."},
    validation_error: {422, "Request validation failed."},
    nothing_to_commit: {422, "A publish has to name the proposals it publishes."},
    annotation_not_found: {422, "The annotation does not belong to this document."},
    task_blocked: {422, "The task is blocked by unfinished dependencies."},
    review_round_open: {422, "The document already has an open review round."},
    invalid_block_op: {422, "The block operation is invalid."},
    invalid_markdown: {422, "The Markdown body could not be parsed."},
    duplicate_proposal: {422, "A proposal is named more than once in this publish."},
    # Two selected proposals that cannot both be true. Refused rather than
    # ordered: picking one of them is the decision this system leaves to a
    # person, and doing it here would do it invisibly.
    conflicting_selection: {422, "Two of the selected proposals claim the same thing."},
    # A selected change needs something the selection leaves out -- a move whose
    # destination this same publish removes.
    unresolved_dependency:
      {422, "A selected proposal depends on something this publish does not include."},
    # Never inferred. A body written against a revision nobody named could be
    # anything, and stamping the latest one onto it would turn a stale rewrite
    # into a silent revert.
    base_revision_required: {422, "The revision this was written against has to be named."},
    invalid_estimate: {422, "The task estimate is invalid."},
    invalid_difficulty: {422, "The task difficulty is invalid."},
    invalid_actual: {422, "The recorded actual duration is invalid."},
    # Scheduling a task ahead of work it waits for. Carries both ends and both
    # days, because "which one do I move" is the next question either way.
    dependency_out_of_order:
      {422, "A task cannot be scheduled before the work it is waiting for."},
    # Filing a document as a work breakdown, and adopting one. Both ends of the
    # same axis: a document has to be adopted before it can be filed, and a
    # document already filed cannot be filed again.
    document_not_formal: {422, "The document has to be adopted, and not already used, for this."},
    # A shortcut somebody created through the API has no default wording to be
    # put back to: nobody but its author ever chose one.
    not_a_preset:
      {422, "This prompt shortcut was not shipped with the system, so it has no default."},
    # One document named twice in one batch commit. Two ideas about what a
    # single commit is, and the second would be against a revision the first
    # had just replaced.
    duplicate_document: {422, "A document appears more than once in this commit."},
    # Both mean the document is not the shape a breakdown is, which is a thing
    # to fix in the document.
    no_chunks: {422, "The document has no headings, so there is no work in it to file."},
    task_before_chunk:
      {422, "A task heading stands above the first chunk heading, so it belongs to nothing."},
    corrupt_image: {422, "The image header could not be read."},
    # Asked to resolve more references than one request carries. Refused rather
    # than truncated: a caller handed back half its links would render the rest
    # as broken, which reads as data loss instead of a limit.
    too_many_references: {422, "Too many references in one request. Ask in smaller batches."},
    # Asked to search a kind of thing nothing is indexed under. Said rather than
    # answered with an empty list: the question could never have found anything,
    # which is a mistake in the request rather than a result.
    unsearchable_type: {422, "Nothing of that kind is indexed for search."},
    # A body pointing at something that is not there. The offending addresses
    # come back in `details.uris` so that whoever wrote them can fix those
    # rather than re-read the whole document.
    # An empty query embeds to a vector like any other string, and that vector
    # has neighbours -- so the alternative to refusing is a list ordered by
    # nothing, which looks like an answer. Browsing is a different endpoint.
    blank_query: {422, "A search needs something to search for."},
    # Asked to rerank more candidates than one request carries. Refused rather
    # than clamped: the point of naming a depth is to compare it against
    # another, and a caller quietly given a different one draws the wrong
    # conclusion from the results.
    recall_limit_too_large:
      {422, "Too many candidates to rerank in one request. Ask for a smaller recall_limit."},
    unresolvable_references:
      {422, "The body points at things that do not exist. Check the rinto:// addresses."},
    webhook_delivery_not_failed: {409, "Only failed webhook deliveries can be retried."},
    webhook_rule_unavailable: {409, "The webhook rule is no longer available for this retry."},
    internal_server_error: {500, "An internal server error occurred."},
    # Searching without the service that does the searching. Told apart from
    # `ai_unavailable` for the same reason `token_not_configured` is told apart
    # from `unauthorized`: this one is an installation nobody finished
    # configuring, and no amount of retrying will change it.
    ai_not_configured:
      {503, "The server was started without RINTO_AI_TOKEN, so it cannot search."},
    ai_unavailable: {503, "The inference service could not complete the search."},
    storage_unavailable: {503, "Attachment storage could not prepare a direct upload."},
    attachment_unwritable: {500, "The attachment could not be stored."},
    attachment_in_use: {409, "This attachment is still referenced and cannot be deleted."},
    attachment_undeletable:
      {503, "The attachment could not be deleted from storage. Retry when storage is available."},
    attachment_unreadable: {500, "The attachment bytes are missing or unreadable."}
  }

  @template_codes %{
    "400.json" => :bad_request,
    "401.json" => :unauthorized,
    "404.json" => :not_found,
    "422.json" => :validation_error,
    "500.json" => :internal_server_error
  }

  @chat_codes Map.new(
                for {code, _} <- @errors,
                    "chat_" <> name <- [Atom.to_string(code)],
                    do: {name, code}
              )

  def chat_code(reason), do: Map.fetch!(@chat_codes, Atom.to_string(reason))

  @spec codes() :: [atom()]
  def codes, do: Map.keys(@errors)

  @spec status!(atom()) :: pos_integer()
  def status!(code) do
    {status, _message} = Map.fetch!(@errors, code)
    status
  end

  def render(template, assigns) do
    code = Map.get(assigns, :code, Map.get(@template_codes, template, :internal_server_error))
    details = Map.get(assigns, :details, %{})
    {_status, message} = Map.fetch!(@errors, code)

    %{
      error: code,
      message: message,
      details: details
    }
  end

  def template_not_found(template, assigns), do: render(template, assigns)
end
