defmodule RintoPMOWeb.ErrorJSONTest do
  use ExUnit.Case, async: true

  alias RintoPMOWeb.ErrorJSON

  @errors %{
    task_sync_conflict:
      {409, "Task synchronization conflicts with existing work. No tasks were changed.",
       %{key: "T001"}},
    chat_invalid_request:
      {422, "The chat request, submission ID, or resource references are invalid.", %{}},
    chat_unauthorized: {502, "Multica rejected the configured chat credential.", %{}},
    chat_forbidden: {403, "Multica denied access to this operation.", %{}},
    chat_session_not_found: {404, "The Multica chat session no longer exists.", %{}},
    chat_archived:
      {409, "The Multica chat session is archived and cannot receive messages.", %{}},
    chat_rejected: {422, "Multica rejected the chat request.", %{}},
    chat_conflict:
      {409, "Multica refused the chat request because it conflicts with its current state.", %{}},
    chat_not_configured: {503, "The server has no usable Multica chat configuration.", %{}},
    chat_timeout: {504, "The Multica chat request timed out.", %{}},
    chat_unavailable: {503, "Multica chat is temporarily unavailable.", %{}},
    chat_image_storage_unavailable: {503, "Chat image upload credentials are unavailable.", %{}},
    chat_image_not_ready: {409, "A chat image is unavailable or expired.", %{}},
    chat_image_invalid:
      {422, "The uploaded content is not a supported image within the pixel limit.", %{}},
    chat_image_snapshot_unavailable: {503, "The chat image could not be safely prepared.", %{}},
    chat_image_binding_unavailable: {503, "The chat images could not be bound.", %{}},
    chat_unexpected_response: {502, "Multica returned an unexpected chat response.", %{}},
    bad_request: {400, "The request is invalid.", %{parameter: "limit", reason: "is invalid"}},
    unauthorized: {401, "The request carries no valid actor token.", %{}},
    invalid_mcp_token_request: {422, "Send only actor_id and capability_keys as JSON.", %{}},
    invalid_mcp_token_update_request: {422, "Send only capability_keys as JSON.", %{}},
    invalid_capability_keys:
      {422, "Select distinct keys from the current MCP capability catalog.", %{}},
    ineligible_actor: {422, "Select an enabled, unarchived PMO actor.", %{}},
    mcp_token_store_unavailable: {503, "MCP token management is temporarily unavailable.", %{}},
    token_not_configured:
      {401, "The server was started without RINTO_TOKEN, so it can answer nothing.", %{}},
    human_actor_missing:
      {401, "This installation has no human actor. Run `mix rinto.actors.setup_human`.", %{}},
    task_not_yours: {403, "The task is assigned to someone else.", %{assignee_id: "actor-1"}},
    not_found: {404, "The requested resource was not found.", %{}},
    not_convertible:
      {422, "This input cannot identify one supported PMO resource without loss.", %{}},
    reference_read_forbidden: {403, "The credential cannot access this resource type.", %{}},
    reference_origin_not_configured:
      {503, "The PMO frontend HTTPS origin is not configured.", %{}},
    proposal_not_found:
      {404, "The proposal does not belong to this document.", %{proposal_ids: ["proposal-1"]}},
    image_too_large:
      {413, "The image exceeds the size accepted for inline use.",
       %{byte_size: 20_000_001, limit: 20_000_000}},
    unsupported_image:
      {415, "The file is not an image format that can be sent to a model.",
       %{supported: ["image/png", "image/jpeg"]}},
    stale_document:
      {409, "Read the current revision and rebase your changes before retrying.",
       %{base_version: 2, current_version: 3, diff: []}},
    working_copy_conflict:
      {409, "Read your current working copy before saving again.", %{current_version: 2}},
    working_copy_required:
      {409, "Edit your working copy and publish only selected changes.", %{}},
    proposal_expired:
      {409, "This proposal has changed or expired. Refresh the review.", %{proposal_id: "old-id"}},
    document_read_only: {409, "This document cannot be edited in its current state.", %{}},
    human_publication_required:
      {403, "Only the installation owner can publish formal changes.", %{}},
    stale_review_document:
      {409, "The workset document has changed. Read the latest version before saving again.", %{}},
    review_archived: {409, "The workset is archived. Restore it before making changes.", %{}},
    invalid_prototype_bundle:
      {422, "Send a nonempty files array with relative paths and base64 content.", %{}},
    unsupported_prototype_media_type: {415, "Upload prototype bundles as application/json.", %{}},
    prototype_too_large:
      {413, "The prototype file, bundle or workset exceeds its storage limit.", %{}},
    prototype_path_conflict:
      {409, "A file path is already used by a file or directory in this prototype.", %{}},
    prototype_not_ready: {409, "Upload the prototype's HTML entry before opening it.", %{}},
    prototype_preview_unavailable:
      {503, "No isolated prototype preview origin is available.", %{}},
    task_state_conflict:
      {409, "The task is no longer in the expected state.", %{current_status: "in_progress"}},
    task_already_claimed:
      {409, "The task has already been claimed by someone else.",
       %{assignee_id: "actor-1", status: "open"}},
    dependency_cycle:
      {409, "The task dependency would create a cycle.", %{cycle: ["task-1", "task-2"]}},
    unresolved_contention:
      {409, "Something else claims this change too, and nobody has chosen between them.",
       %{proposal_id: "proposal-1", conflicting_proposal_ids: ["proposal-2"]}},
    validation_error: {422, "Request validation failed.", %{name: ["can't be blank"]}},
    unknown_block:
      {422, "The block is not part of the document's latest revision.", %{block_id: "block-1"}},
    nothing_to_commit: {422, "A publish has to name the proposals it publishes.", %{}},
    invalid_input_kind:
      {422, "The propose input is not a kind this endpoint accepts.",
       %{kind: "wormhole", allowed: ["document", "block", "title"]}},
    annotation_not_found:
      {422, "The annotation does not belong to this document.", %{annotation_id: "annotation-1"}},
    invalid_proposal_agent:
      {422, "A proposal must name an available Multica agent.",
       %{agent_id: ["must name an available Multica agent"]}},
    task_blocked:
      {422, "The task is blocked by unfinished dependencies.", %{blocking_tasks: ["task-1"]}},
    review_round_open:
      {422, "The document already has an open review round.", %{open_round_id: "round-1"}},
    duplicate_document:
      {422, "A document appears more than once in this commit.", %{document_id: "doc-1"}},
    invalid_block_op:
      {422, "The block operation is invalid.", %{op_index: 0, reason: "duplicate block ID"}},
    default_project_missing:
      {422, "The default project does not exist. Run `mix rinto.actors.setup_human`.",
       %{slug: "personal"}},
    invalid_markdown:
      {422, "The Markdown body could not be parsed.", %{markdown: ["is invalid"]}},
    no_change_proposed: {422, "The proposed body is the document that already exists.", %{}},
    proposal_not_live:
      {409, "The proposal has already been accepted, rejected or superseded.",
       %{proposal_ids: ["proposal-1"], statuses: ["accepted"]}},
    already_adopted:
      {409, "Another candidate for this change is already adopted.",
       %{proposal_id: "proposal-1", adopted_proposal_id: "proposal-2"}},
    needs_reconfirmation:
      {409, "The text this proposal was written against has changed. Adopt it again to confirm.",
       %{proposal_id: "proposal-1", reason: "content_diverged"}},
    proposal_not_applicable:
      {422, "The proposal cannot be applied to the document as it stands.",
       %{proposal_id: "proposal-1", reason: "target_deleted"}},
    duplicate_proposal:
      {422, "A proposal is named more than once in this publish.", %{proposal_id: "proposal-1"}},
    conflicting_selection:
      {422, "Two of the selected proposals claim the same thing.",
       %{conflicts: [%{proposal_ids: ["proposal-1", "proposal-2"], reason: "competing_text"}]}},
    unresolved_dependency:
      {422, "A selected proposal depends on something this publish does not include.",
       %{proposal_ids: ["proposal-1"]}},
    move_cycle:
      {422, "The selected moves each want to follow the other.",
       %{proposal_ids: ["proposal-1", "proposal-2"]}},
    base_revision_required: {422, "The revision this was written against has to be named.", %{}},
    unknown_revision:
      {422, "The named revision does not belong to this document.", %{revision_id: "rev-1"}},
    invalid_estimate:
      {422, "The task estimate is invalid.", %{field: "likely", reason: "must be ordered"}},
    invalid_difficulty:
      {422, "The task difficulty is invalid.",
       %{field: "difficulty", reason: "must be a Fibonacci story point (1, 2, 3, 5, 8, 13, 21)"}},
    invalid_actual:
      {422, "The recorded actual duration is invalid.",
       %{field: "actual_minutes", reason: "must be a non-negative whole number of minutes"}},
    dependency_out_of_order:
      {422, "A task cannot be scheduled before the work it is waiting for.",
       %{depends_on_id: "task-2", depends_on_planned_start_on: "2026-09-14"}},
    document_not_formal:
      {422, "The document has to be adopted, and not already used, for this.", %{status: "draft"}},
    no_chunks: {422, "The document has no headings, so there is no work in it to file.", %{}},
    task_before_chunk:
      {422, "A task heading stands above the first chunk heading, so it belongs to nothing.", %{}},
    corrupt_image: {422, "The image header could not be read.", %{}},
    too_many_references:
      {422, "Too many references in one request. Ask in smaller batches.",
       %{max: 200, given: 201}},
    unsearchable_type:
      {422, "Nothing of that kind is indexed for search.",
       %{type: "proposal", searchable: ["block", "task"]}},
    blank_query: {422, "A search needs something to search for.", %{}},
    recall_limit_too_large:
      {422, "Too many candidates to rerank in one request. Ask for a smaller recall_limit.",
       %{max: 1000, given: 5000}},
    unresolvable_references:
      {422, "The body points at things that do not exist. Check the rinto:// addresses.",
       %{uris: ["rinto://task/01936f2a-1c4e-7c3a-9f1b-2d4e6a8b0c1d"]}},
    webhook_delivery_not_failed: {409, "Only failed webhook deliveries can be retried.", %{}},
    webhook_rule_unavailable:
      {409, "The webhook rule is no longer available for this retry.", %{}},
    fact_index_updating: {503, "The current fact index is updating. Try again shortly.", %{}},
    habit_index_updating: {503, "The current habit index is updating. Try again shortly.", %{}},
    knowledge_content_conflict:
      {409, "The content has changed. Read the current version and retry.",
       %{current_content_seq: 2}},
    knowledge_agent_required: {403, "Creation requires an eligible agent's MCP credential.", %{}},
    skill_artifact_conflict:
      {409, "The artifact is already registered with different sources.", %{}},
    admission_unavailable: {503, "The change could not be recorded. Try again shortly.", %{}},
    request_id_conflict: {409, "This request ID is already used with different parameters.", %{}},
    requirement_version_conflict:
      {409, "Read the current requirement status sequence before retrying.", %{}},
    requirement_read_only: {409, "Archived requirements and projects are read-only.", %{}},
    requirement_open_descendants:
      {409, "Finish or cancel open descendants before completing the parent.", %{}},
    requirement_actor_forbidden: {403, "This operation requires a different kind of actor.", %{}},
    requirement_not_leaf: {422, "Only leaves have independent estimates.", %{}},
    requirement_review_evidence:
      {422,
       "Whole-requirement review evidence is required only when submitting a leaf for acceptance."},
    invalid_requirement_transition: {422, "This requirement transition is not allowed.", %{}},
    invalid_requirement_estimate:
      {422,
       "Send all four fields: ordered non-negative integer minutes and Fibonacci difficulty."},
    fact_revision_conflict:
      {409, "The fact no longer has the expected current revision.",
       %{current_revision_id: "rev-2"}},
    ineligible_exploration_actor: {422, "Select an active Multica agent for exploration.", %{}},
    fact_archived: {409, "The fact has been archived.", %{}},
    habit_archived: {409, "The habit has been archived.", %{}},
    habit_revision_conflict: {409, "The habit no longer has the expected current revision.", %{}},
    skill_source_conflict:
      {409, "The skill's source versions or confirmed coverage do not match.", %{}},
    knowledge_result_too_large:
      {422, "The complete result exceeds the transfer budget. Narrow the filters.",
       %{required_bytes: 70_000, available_bytes: 65_536}},
    skill_too_large:
      {422, "The complete temporary skill exceeds the transfer budget.",
       %{required_bytes: 96, available_bytes: 64}},
    internal_server_error: {500, "An internal server error occurred.", %{}},
    ai_not_configured:
      {503, "The server was started without RINTO_AI_TOKEN, so it cannot search.", %{}},
    ai_unavailable: {503, "The inference service could not complete the search.", %{status: 502}},
    not_a_preset:
      {422, "This prompt shortcut was not shipped with the system, so it has no default.", %{}},
    storage_unavailable: {503, "Attachment storage could not prepare a direct upload.", %{}},
    attachment_unwritable: {500, "The attachment could not be stored.", %{reason: "enospc"}},
    attachment_undeletable:
      {503, "The attachment could not be deleted from storage. Retry when storage is available.",
       %{reason: "storage_unavailable"}},
    attachment_unreadable:
      {500, "The attachment bytes are missing or unreadable.", %{reason: "enoent"}}
  }

  for {code, {status, message, details}} <- @errors do
    test "renders the #{code} error" do
      assert ErrorJSON.status!(unquote(code)) == unquote(status)

      assert ErrorJSON.render("#{unquote(status)}.json", %{
               code: unquote(code),
               details: unquote(Macro.escape(details))
             }) == %{
               error: unquote(code),
               message: unquote(message),
               details: unquote(Macro.escape(details))
             }
    end
  end

  test "the catalog contains exactly the supported error codes" do
    assert MapSet.new(ErrorJSON.codes()) == MapSet.new(Map.keys(@errors))
  end

  test "renders errors raised outside a fallback controller" do
    assert ErrorJSON.render("404.json", %{}) == %{
             error: :not_found,
             message: "The requested resource was not found.",
             details: %{}
           }
  end

  test "falls back to an internal server error" do
    assert ErrorJSON.template_not_found("unknown.json", %{}) == %{
             error: :internal_server_error,
             message: "An internal server error occurred.",
             details: %{}
           }
  end
end
