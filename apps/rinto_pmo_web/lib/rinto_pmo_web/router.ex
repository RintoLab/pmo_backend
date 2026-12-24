defmodule RintoPMOWeb.Router do
  use RintoPMOWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
    # No route is exempt. There is nothing to bootstrap over HTTP and nothing
    # to recover: the token is agreed in advance and configured on both sides,
    # so a client that cannot authenticate is a client with the wrong config
    # file, which is not something this API can fix for it.
    plug RintoPMOWeb.Plugs.ActorToken
  end

  scope "/", RintoPMOWeb do
    post "/webhooks/:id", WebhookController, :inbound, log: false
    get "/notify/:id", NotifyController, :show
  end

  pipeline :no_store do
    plug :put_cache_control
  end

  scope "/api/v1/references", RintoPMOWeb.V1 do
    # Include the header on refusals from :api as well as on successful targets.
    pipe_through [:no_store, :api]
    get "/target/:type/:id", ReferenceController, :target
  end

  scope "/api/v1/notifications", RintoPMOWeb.V1 do
    pipe_through [:no_store, :api]
    get "/receipts/:id", NotificationController, :receipt
    post "/pull", NotificationController, :pull, log: false
  end

  defp put_cache_control(conn, _opts),
    do: Plug.Conn.put_resp_header(conn, "cache-control", "no-store")

  pipeline :mcp_token_management do
    plug RintoPMOWeb.Plugs.CredentialIngress, :require_management
    plug :accepts, ["json"]
  end

  # CredentialIngress checks and strips the existing web Bearer before instrumentation.
  scope "/api/v1/mcp-tokens", RintoPMOWeb.V1 do
    pipe_through :mcp_token_management

    get "/catalog", MCPTokenController, :catalog
    get "/", MCPTokenController, :index
    # Management writes may include historical grant keys. Log only normalized
    # compatibility hits in the controller, not raw Phoenix dispatch params.
    post "/", MCPTokenController, :create, log: false
    patch "/:id", MCPTokenController, :update, log: false
    delete "/:id", MCPTokenController, :delete
  end

  scope "/api/v1/cases", RintoPMOWeb.V1 do
    pipe_through [:no_store, :api]
    get "/", CaseController, :index, log: false
    get "/search", CaseController, :search, log: false
    post "/", CaseController, :create, log: false
    get "/:id", CaseController, :show
    patch "/:id", CaseController, :update, log: false
    get "/:id/revisions", CaseController, :revisions
    get "/:id/revisions/:revision_id", CaseController, :revision
    get "/:id/labels", CaseController, :labels
    put "/:id/labels/:label_id", CaseController, :bind_label, log: false
    delete "/:id/labels/:label_id", CaseController, :unbind_label
    put "/:id/facts/:target_id", CaseController, :link_fact, log: false
    delete "/:id/facts/:target_id", CaseController, :unlink_fact
    put "/:id/habits/:target_id", CaseController, :link_habit, log: false
    delete "/:id/habits/:target_id", CaseController, :unlink_habit
    put "/:id/pending-delete", CaseController, :void, log: false
    delete "/:id/pending-delete", CaseController, :unvoid, log: false
    get "/:id/deletion-impact", CaseController, :impact
    delete "/:id", CaseController, :delete, log: false
  end

  scope "/api/v1/worksets/:id/attachments", RintoPMOWeb.V1 do
    pipe_through [:no_store, :api]
    post "/uploads", DraftBookUploadController, :create, log: false
  end

  scope "/api/v1/worksets/:id/documents/:document_id/revisions/:revision_id", RintoPMOWeb.V1 do
    pipe_through [:no_store, :api]
    get "/annotations", DraftBookDiscussionController, :list
    post "/annotations", DraftBookDiscussionController, :create
    get "/annotations/:annotation_id", DraftBookDiscussionController, :show
    post "/annotations/:annotation_id/replies", DraftBookDiscussionController, :reply
    post "/annotations/:annotation_id/confirm", DraftBookDiscussionController, :confirm
    delete "/annotations/:annotation_id/confirm", DraftBookDiscussionController, :reopen

    get "/attachments/:attachment_id/content", DraftBookDiscussionController, :attachment,
      log: false

    get "/annotations/:annotation_id/attachments/:attachment_id/content",
        DraftBookDiscussionController,
        :attachment, log: false

    get "/annotations/:annotation_id/replies/:reply_id/attachments/:attachment_id/content",
        DraftBookDiscussionController,
        :attachment, log: false
  end

  scope "/api/v1/reviews/:id/documents/:document_id/revisions/:revision_id", RintoPMOWeb.V1 do
    pipe_through [:no_store, :api]
    get "/annotations", DraftBookDiscussionController, :list
    post "/annotations", DraftBookDiscussionController, :create
    get "/annotations/:annotation_id", DraftBookDiscussionController, :show
    post "/annotations/:annotation_id/replies", DraftBookDiscussionController, :reply
    post "/annotations/:annotation_id/confirm", DraftBookDiscussionController, :confirm
    delete "/annotations/:annotation_id/confirm", DraftBookDiscussionController, :reopen

    get "/attachments/:attachment_id/content", DraftBookDiscussionController, :attachment,
      log: false

    get "/annotations/:annotation_id/attachments/:attachment_id/content",
        DraftBookDiscussionController,
        :attachment, log: false

    get "/annotations/:annotation_id/replies/:reply_id/attachments/:attachment_id/content",
        DraftBookDiscussionController,
        :attachment, log: false
  end

  scope "/mcp", RintoPMOWeb.V1 do
    pipe_through :no_store
    get "/attachment-download/:ticket", RevisionDiscussionController, :mcp_attachment, log: false
  end

  scope "/api/v1/documents/:document_id/revisions/:revision_id", RintoPMOWeb.V1 do
    pipe_through [:no_store, :api]

    get "/", DocumentRevisionController, :show
    get "/annotations", RevisionDiscussionController, :index
    post "/annotations", RevisionDiscussionController, :create, log: false
    get "/annotations/:annotation_id", RevisionDiscussionController, :show
    patch "/annotations/:annotation_id", RevisionDiscussionController, :update, log: false
    delete "/annotations/:annotation_id", RevisionDiscussionController, :delete, log: false

    post "/annotations/:annotation_id/replies", RevisionDiscussionController, :create_reply,
      log: false

    patch "/annotations/:annotation_id/replies/:reply_id",
          RevisionDiscussionController,
          :update_reply,
          log: false

    delete "/annotations/:annotation_id/replies/:reply_id",
           RevisionDiscussionController,
           :delete_reply,
           log: false

    post "/annotations/:annotation_id/confirm", RevisionDiscussionController, :confirm, log: false

    delete "/annotations/:annotation_id/confirm", RevisionDiscussionController, :unconfirm,
      log: false

    post "/attachments/uploads", RevisionDiscussionController, :prepare_upload, log: false

    get "/attachments/:attachment_id/content", RevisionDiscussionController, :attachment,
      log: false

    get "/annotations/:annotation_id/attachments/:attachment_id/content",
        RevisionDiscussionController,
        :attachment,
        log: false

    get "/annotations/:annotation_id/replies/:reply_id/attachments/:attachment_id/content",
        RevisionDiscussionController,
        :attachment,
        log: false
  end

  scope "/api/v1", RintoPMOWeb.V1 do
    pipe_through [:no_store, :api]
    get "/business-search", BusinessSearchController, :index
  end

  for {segment, type} <- [{"facts", :fact}, {"habits", :habit}] do
    scope "/api/v1/#{segment}/:id/revisions/:rid", RintoPMOWeb.V1,
      private: %{knowledge_type: type} do
      pipe_through [:no_store, :api]
      get "/annotations", KnowledgeDiscussionController, :index
      post "/annotations", KnowledgeDiscussionController, :create
      get "/annotations/:aid", KnowledgeDiscussionController, :show
      post "/annotations/:aid/replies", KnowledgeDiscussionController, :reply
      post "/annotations/:aid/confirm", KnowledgeDiscussionController, :close
      delete "/annotations/:aid/confirm", KnowledgeDiscussionController, :reopen

      get "/attachments/:attachment_id/content", KnowledgeDiscussionController, :download,
        log: false

      get "/annotations/:aid/attachments/:attachment_id/content",
          KnowledgeDiscussionController,
          :download, log: false

      get "/annotations/:aid/replies/:reply_id/attachments/:attachment_id/content",
          KnowledgeDiscussionController,
          :download, log: false
    end
  end

  scope "/api/v1", RintoPMOWeb.V1 do
    pipe_through :api

    post "/habits/:id/confirm", KnowledgeController, :habit_confirm
    get "/habits/:id/revisions/:revision_id/approval", KnowledgeController, :habit_approval

    post "/habits/:id/revisions/:revision_id/confirm",
         KnowledgeController,
         :habit_confirm_revision

    post "/habits/:id/revisions/:revision_id/reject", KnowledgeController, :habit_reject_revision
    post "/habits/:id/exploration-requests", KnowledgeController, :habit_explore_resource
    get "/facts/:id/revisions/:revision_id/approval", KnowledgeController, :fact_approval
    post "/facts/:id/confirm", KnowledgeController, :fact_confirm
    post "/facts/:id/reject", KnowledgeController, :fact_reject

    get "/facts/:id/revisions", KnowledgeRevisionController, :fact_index
    get "/facts/:id/revisions/:rid", KnowledgeRevisionController, :fact_show
    post "/facts/:id/revisions", KnowledgeRevisionController, :fact_create
    post "/facts/:id/revisions/preview", KnowledgeRevisionController, :fact_preview

    get "/habits/:id/revisions", KnowledgeRevisionController, :habit_index
    get "/habits/:id/revisions/:rid", KnowledgeRevisionController, :habit_show
    post "/habits/:id/revisions", KnowledgeRevisionController, :habit_create
    post "/habits/:id/revisions/preview", KnowledgeRevisionController, :habit_preview
    post "/facts/:id/explorations", KnowledgeController, :fact_request_exploration
    post "/facts/:id/exploration-requests", KnowledgeController, :fact_explore_resource
    post "/skills/:id/confirm", KnowledgeController, :skill_confirm

    # Who the token says you are. This is the whole of "log in": there is no
    # session to establish, so a client resolves its identity once and keeps it.
    # Nothing here can change the token -- it is configuration on both sides,
    # and rotating it means editing those files and restarting.
    get "/actors/me", ActorController, :me

    resources "/actors", ActorController, only: [:index, :show, :create, :update]

    post "/notify/registrations", NotifyAdminController, :create_registration
    get "/notify/registrations/:id", NotifyAdminController, :registration
    get "/notify/bots", NotifyAdminController, :index
    get "/notify/bots/:id", NotifyAdminController, :show
    delete "/notify/bots/:id", NotifyAdminController, :delete
    post "/notify/bots/:id/binding", NotifyAdminController, :challenge
    post "/notify/bots/:id/revoke-binding", NotifyAdminController, :revoke
    post "/notify/bots/:id/test", NotifyAdminController, :test_delivery
    get "/notifications/events", NotificationController, :events
    get "/notifications/inbound-webhooks", NotificationController, :inbound_webhooks
    post "/notifications/inbound-webhooks", NotificationController, :create_inbound_webhook
    delete "/notifications/inbound-webhooks/:id", NotificationController, :delete_inbound_webhook
    get "/notifications/targets", NotificationController, :targets
    post "/notifications/targets", NotificationController, :register
    put "/notifications/targets/:id", NotificationController, :edit_target
    delete "/notifications/targets/:id", NotificationController, :delete_target
    post "/notifications/targets/:id/test", NotificationController, :test_target
    get "/notifications/rules", NotificationController, :rules
    post "/notifications/rules", NotificationController, :create
    put "/notifications/rules/:id", NotificationController, :update
    patch "/notifications/rules/:id", NotificationController, :toggle
    delete "/notifications/rules/:id", NotificationController, :delete_rule
    get "/notifications/rules/:id/history", NotificationController, :history
    post "/notifications/rules/:id/deliveries/:delivery_id/retry", NotificationController, :retry

    get "/labels", LabelController, :label_list
    get "/properties", PropertyController, :index
    get "/properties/:id", PropertyController, :show
    post "/properties", PropertyController, :create
    patch "/properties/:id", PropertyController, :update
    get "/knowledge-library", KnowledgeLibraryController, :show

    resources "/worksets", WorksetController, only: [:index, :show, :create, :update, :delete]
    post "/worksets/:id/restore", WorksetController, :restore
    get "/worksets/:id/documents", WorksetController, :documents
    post "/worksets/:id/documents", WorksetController, :create_document
    get "/worksets/:id/documents/:document_id", WorksetController, :document
    patch "/worksets/:id/documents/:document_id", WorksetController, :update_document
    get "/worksets/:id/documents/:document_id/revisions", WorksetController, :revisions

    get "/worksets/:id/documents/:document_id/revisions/:revision_id",
        WorksetController,
        :revision

    scope "/worksets/:id/prototypes" do
      get "/", WorksetPrototypeController, :index
      post "/", WorksetPrototypeController, :create
      post "/:prototype_id/files", WorksetPrototypeController, :append
      post "/:prototype_id/preview", WorksetPrototypeController, :preview
    end

    # Legacy collection API remains available for existing clients.
    resources "/reviews", ReviewController, only: [:index, :show, :create, :update, :delete]
    post "/reviews/:id/restore", ReviewController, :restore
    get "/reviews/:id/documents", ReviewController, :documents
    post "/reviews/:id/documents", ReviewController, :create_document
    get "/reviews/:id/documents/:document_id", ReviewController, :document
    patch "/reviews/:id/documents/:document_id", ReviewController, :update_document
    get "/reviews/:id/documents/:document_id/revisions", ReviewController, :revisions
    get "/reviews/:id/documents/:document_id/revisions/:revision_id", ReviewController, :revision

    # The quick prompts offered beside the composer. Rows rather than a table
    # baked into the client, so that rewording one is a request instead of a
    # release -- and so the client stops knowing which of them exist.
    #
    # No filter on `index`: which ones to show follows from what the message
    # being composed references, and that changes on every mention added or
    # removed. The client holds the list and matches it.
    resources "/prompt_shortcuts", PromptShortcutController,
      only: [:index, :show, :create, :update, :delete]

    # Puts a preset's prompt back to what the last deployment wrote. An action
    # rather than a field: see the controller.
    post "/prompt_shortcuts/:id/reset", PromptShortcutController, :reset
    # What each week holds and what did not fit.
    get "/schedule", ScheduleController, :index
    get "/requirement-schedule", RequirementScheduleController, :index

    # The same subject read backwards: not a forecast but what the clocks
    # recorded. A separate endpoint rather than a flag, because a client that
    # could ask for both at once would get one shape carrying two kinds of
    # claim.
    get "/history", ScheduleController, :history

    # The same record read as arithmetic: what the estimates turned out to be
    # worth, by week and by story point. It is the only loop that lets the
    # estimator be checked against anything, and it was missing for as long as
    # the numbers have been collected.
    get "/calibration", CalibrationController, :index

    # Every dependency edge at once. `/tasks/:id/dependencies` answers about
    # one task, which is a request per bar for anything drawing arrows; this
    # is the same facts in one call, as bare pairs of ids.
    get "/dependencies", TaskController, :edges

    # Which days are not what the weekend rule says. Statutory holidays and the
    # weekends worked to make up for them are fetched daily and are read-only
    # here; leave is the half a person writes, and is the reason this table
    # would be worth having even if the importer never ran.
    get "/calendar/days", CalendarController, :index
    put "/calendar/days/:day/leave", CalendarController, :put_leave
    delete "/calendar/days/:day/leave", CalendarController, :delete_leave

    get "/requirements", RequirementController, :index
    get "/requirements/label-candidates", RequirementLabelController, :candidates
    post "/requirements", RequirementController, :create
    get "/requirements/:id/labels", RequirementLabelController, :index
    get "/requirements/:id/document-references", RequirementController, :document_references
    put "/requirements/:id/labels/:label_id", RequirementLabelController, :bind
    delete "/requirements/:id/labels/:label_id", RequirementLabelController, :unbind
    post "/requirements/:id/schedule", RequirementScheduleController, :create
    patch "/requirements/:id/schedule", RequirementScheduleController, :update
    delete "/requirements/:id/schedule", RequirementScheduleController, :delete
    post "/requirements/:id/transitions", RequirementTrackingController, :transition
    get "/requirements/:id/status-log", RequirementTrackingController, :status_log
    get "/requirements/:id/tracking", RequirementTrackingController, :summary
    put "/requirements/:id/estimate", RequirementTrackingController, :replace_estimate

    post "/requirements/:id/body/attachments/uploads", RequirementBodyUploadController, :create,
      log: false

    get "/requirements/:id/body/revisions", RequirementController, :revisions
    get "/requirements/:id/body/revisions/:rid", RequirementController, :revision

    scope "/requirements/:id/body/revisions/:rid" do
      get "/annotations", RequirementBodyDiscussionController, :index
      post "/annotations", RequirementBodyDiscussionController, :create
      get "/annotations/:aid", RequirementBodyDiscussionController, :show
      post "/annotations/:aid/replies", RequirementBodyDiscussionController, :reply
      post "/annotations/:aid/confirm", RequirementBodyDiscussionController, :confirm
      delete "/annotations/:aid/confirm", RequirementBodyDiscussionController, :reopen
      get "/attachments/:attachment_id/content", RequirementBodyDiscussionController, :attachment

      get "/annotations/:aid/attachments/:attachment_id/content",
          RequirementBodyDiscussionController,
          :attachment

      get "/annotations/:aid/replies/:reply_id/attachments/:attachment_id/content",
          RequirementBodyDiscussionController,
          :attachment
    end

    get "/requirements/:id", RequirementController, :show
    patch "/requirements/:id", RequirementController, :update

    delete "/requirements/:id", RequirementController, :delete

    # How a Markdown body would be cut into blocks, without creating anything.
    # The split happens here, so this is where an author checks it.
    post "/documents/preview_blocks", DocumentController, :preview_blocks

    # What the `rinto://` links in a body point at: titles to preview, and
    # whether the target is still there. A POST for the same reason
    # `preview_blocks` is one -- a read whose input does not fit in a URL.
    post "/references/resolve", ReferenceController, :resolve

    # The other direction: everything whose text points at one thing. Keyed by
    # the canonical URI, so what a body cites and what is asked here are the
    # same string. The requirement reading view has a separate, scoped
    # projection of outbound document targets from its committed bodies.
    get "/backlinks", BacklinkController, :index

    # Several documents committed together, in one transaction. Flat because it
    # is against no single document -- and not a cross-document commit *entity*:
    # nothing new is stored, it writes the same one revision per document the
    # nested call does. A discussion that changed a design usually changed more
    # than one document, and half of that landing leaves them disagreeing with
    # nothing to say which half is the new answer.
    post "/commits", CommitController, :create

    # Finding things by meaning: an embedded query against embedded content,
    # then a reranker. One kind of thing per request -- see `RintoPMO.Search`
    # on why nothing merges a ranking across types.
    get "/search", SearchController, :index

    # Adopting a scratch document as a formal one. A person's action.
    post "/documents/:id/formalize", DocumentController, :formalize

    # A person's bookmark: pinned documents always sort first. Not a status,
    # and not something an author (or a model) gets to decide on the way past.
    post "/documents/:id/pin", DocumentController, :pin
    post "/documents/:id/unpin", DocumentController, :unpin

    # Filing an adopted task document is a person's action. It becomes
    # `applied` and cannot be filed a second time.
    post "/documents/:id/file_breakdown", DocumentController, :file_breakdown
    post "/documents/:id/tasks/sync", DocumentController, :sync_tasks

    patch "/documents/:id", DocumentController, :update
    put "/documents/:id/publish-lock", DocumentController, :publish_lock

    resources "/document-categories", DocumentCategoryController,
      only: [:index, :create, :update, :delete]

    get "/documents/library", DocumentController, :library
    get "/documents/label-candidates", DocumentLabelController, :candidates
    get "/documents/:id/labels", DocumentLabelController, :index
    put "/documents/:id/labels/:label_id", DocumentLabelController, :bind
    delete "/documents/:id/labels/:label_id", DocumentLabelController, :unbind

    resources "/documents", DocumentController, only: [:index, :show, :create, :delete] do
      resources "/revisions", DocumentRevisionController,
        only: [:index],
        param: "revision_id"

      get "/content", DocumentContentController, :show
      put "/content", DocumentContentController, :update
      get "/pending-resolutions", PendingResolutionController, :index
      post "/pending/:pending_id/resolve", PendingResolutionController, :resolve
      get "/proposals", ProposalController, :index
      get "/proposals/:proposal_id", ProposalController, :show
      post "/proposals/:proposal_id/pin", ProposalController, :pin

      # Where a revision, the annotations it settles, and the proposals it
      # accepts all move together.
      post "/commit", DocumentRevisionController, :commit

      resources "/annotations", AnnotationController,
        only: [:index, :show, :create, :update, :delete] do
        resources "/replies", AnnotationReplyController,
          only: [:create, :update, :delete],
          param: "reply_id"
      end

      # An annotation is over when a person says it is, and that is the only
      # thing this mark means. Deliberately not part of the update payload:
      # editing the wording must never be able to close the thread.
      #
      # A pair rather than three verbs. "Settled by this revision" and "settled
      # without one" are the same decision carrying a different pointer, so
      # `confirm` takes an optional `confirmed_by_revision_id` and there is no
      # second name for the case where it is absent. `DELETE` is the way back,
      # the way it is for a day's leave.
      post "/annotations/:id/confirm", AnnotationController, :confirm
      delete "/annotations/:id/confirm", AnnotationController, :unconfirm
    end

    post "/chat/attachments/uploads", ChatController, :prepare_image_upload
    get "/chat/agents", ChatController, :agents
    get "/chat/sessions", ChatController, :index
    post "/chat/sessions", ChatController, :create
    get "/chat/sessions/:id", ChatController, :show
    patch "/chat/sessions/:id/archive", ChatController, :archive
    get "/chat/sessions/:id/messages", ChatController, :messages
    post "/chat/sessions/:id/messages", ChatController, :send_message

    # What a write has to look like: the shapes `create`, `update` and `split`
    # read. It describes no individual task, and it sits ahead of
    # `resources` so that `schema` is not read as an id.
    get "/tasks/schema", TaskController, :schema

    get "/tasks/stats", TaskController, :stats
    get "/tasks", TaskController, :index
    post "/tasks", TaskController, :create

    # Delete is not the opposite of create here -- `cancel` is what records
    # that work was dropped. This is for rows that should never have existed,
    # such as a breakdown an agent got wrong. Emptying a cover of its last
    # child turns the cover back into a job.
    resources "/tasks", TaskController, only: [:show, :update, :delete]

    # Distribution: a PM pushes with `assign`, an actor pulls with `claim`.
    # Both write the same assignee, so nothing downstream has to know which
    # happened. `release` is the way back to the pool, and is not a cancel --
    # the work still needs doing.
    post "/tasks/:id/assign", TaskController, :assign
    post "/tasks/:id/claim", TaskController, :claim
    post "/tasks/:id/release", TaskController, :release

    # The one thing that moves `kind`, and an operation rather than a field:
    # promoting a job to a cover drops its assignee and its clocks, which must
    # not be able to ride along with an edit of the title.

    # "This cannot start until that is done." Not a field on the task, because
    # an edge belongs to neither end of itself; and not a `rinto://` reference
    # in a body, because `links` rows are derivable from the text they were
    # read out of and this one is a fact somebody asserted.
    get "/tasks/:id/dependencies", TaskController, :dependencies
    post "/tasks/:id/dependencies", TaskController, :add_dependency
    delete "/tasks/:id/dependencies/:depends_on_id", TaskController, :remove_dependency

    # One endpoint per event rather than a settable `status`: the machine is
    # the API, so a client cannot invent a transition the domain refuses.
    post "/tasks/:id/start", TaskController, :start
    post "/tasks/:id/complete", TaskController, :complete
    post "/tasks/:id/cancel", TaskController, :cancel
    post "/tasks/:id/reopen", TaskController, :reopen

    # The only thing a client can ask about a background job, and the only
    # place anything about one is kept. `404` means pruned, which means over --
    # see `RintoPMO.Jobs`.
    get "/jobs/:id", JobController, :show

    resources "/attachments", AttachmentController, only: [:show, :delete]
    get "/attachments/:id/content", AttachmentController, :content

    get "/publish_webhook_rules", PublishWebhookRuleController, :index
    post "/publish_webhook_rules", PublishWebhookRuleController, :create
    get "/publish_webhook_rules/:id", PublishWebhookRuleController, :show
    patch "/publish_webhook_rules/:id", PublishWebhookRuleController, :update
    delete "/publish_webhook_rules/:id", PublishWebhookRuleController, :delete
    post "/publish_webhook_rules/:id/test", PublishWebhookRuleController, :send_test

    get "/publish_webhook_deliveries", PublishWebhookDeliveryController, :index
    get "/publish_webhook_deliveries/:id", PublishWebhookDeliveryController, :show
    post "/publish_webhook_deliveries/:id/retry", PublishWebhookDeliveryController, :retry
  end

  # The same system over MCP, for tool clients.
  #
  # Outside the `:api` pipeline on purpose: `:accepts ["json"]` would refuse the
  # event streams an MCP client may open, and `ActorToken` halts with its own
  # 401, hiding the `WWW-Authenticate` challenge MCP clients look for. The
  # server uses the fresh request grant projected by CredentialIngress. Match
  # the path exactly rather than forwarding the retired toolset subpaths.
  @mcp_json_limit Application.compile_env!(:rinto_pmo_web, :mcp_json_body_limit)
  match :*, "/mcp", RintoPMOWeb.MCP.Servers.All,
    path: "/mcp",
    max_body_bytes: @mcp_json_limit,
    auth_assigns: [:mcp_authorization],
    allowed_hosts: {Application, :fetch_env!, [:rinto_pmo_web, :mcp_allowed_hosts]}
end
