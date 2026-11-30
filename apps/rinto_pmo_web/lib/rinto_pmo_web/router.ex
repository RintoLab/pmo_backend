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

  scope "/notify", RintoPMOWeb do
    post "/", NotifyController, :create
    get "/:id", NotifyController, :show
  end

  scope "/api/v1", RintoPMOWeb.V1 do
    pipe_through :api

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
    post "/notify/bots/:id/binding", NotifyAdminController, :challenge
    post "/notify/bots/:id/revoke-binding", NotifyAdminController, :revoke
    post "/notify/bots/:id/test", NotifyAdminController, :test_delivery
    put "/notify/bots/:id/default", NotifyAdminController, :set_default

    get "/confirmation-session", KnowledgeController, :confirmation_configuration
    post "/confirmation-session", KnowledgeController, :confirmation_session
    get "/habits/temporary-skill", KnowledgeController, :habit_skill_read
    post "/habits/archive", KnowledgeController, :habit_archive
    get "/habits", KnowledgeController, :habit_list
    post "/habits", KnowledgeController, :habit_register
    get "/habits/:id", KnowledgeController, :habit_show
    post "/habits/:id/confirm", KnowledgeController, :habit_confirm
    get "/skills", KnowledgeController, :skill_list
    post "/skills", KnowledgeController, :skill_record
    get "/skills/:id", KnowledgeController, :skill_show

    scope "/projects/:project_id/facts" do
      get "/", KnowledgeController, :fact_list
      post "/", KnowledgeController, :fact_register
      get "/search", KnowledgeController, :fact_search
      post "/archive", KnowledgeController, :fact_archive
      get "/:id", KnowledgeController, :fact_show
      post "/:id/corrections", KnowledgeController, :fact_propose_correction
      post "/:id/revisions/:revision_id/confirm", KnowledgeController, :fact_confirm

      post "/:id/revisions/:revision_id/retry-embedding",
           KnowledgeController,
           :fact_retry_embedding
    end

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

    # Legacy collection API remains available for existing clients.
    resources "/reviews", ReviewController, only: [:index, :show, :create, :update, :delete]
    post "/reviews/:id/restore", ReviewController, :restore
    get "/reviews/:id/documents", ReviewController, :documents
    post "/reviews/:id/documents", ReviewController, :create_document
    get "/reviews/:id/documents/:document_id", ReviewController, :document
    patch "/reviews/:id/documents/:document_id", ReviewController, :update_document
    get "/reviews/:id/documents/:document_id/revisions", ReviewController, :revisions
    get "/reviews/:id/documents/:document_id/revisions/:revision_id", ReviewController, :revision

    # How the two jobs that happen outside a conversation call a model. A
    # runtime choice rather than deploy configuration: it is tuned by reading
    # what came back, and a `config.exs` entry would make each adjustment a
    # release.
    #
    # No `POST`: the keys are `RintoPMO.AIRoles.keys/0` and a row under any
    # other one would configure work nothing runs. `DELETE` empties a role,
    # which is a state both readers handle -- see the context.
    get "/ai_roles", AIRoleController, :index
    put "/ai_roles/:key", AIRoleController, :update
    delete "/ai_roles/:key", AIRoleController, :delete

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
    # What each week holds and what did not fit. Not nested under a project:
    # a week's minutes are shared across every project, so packing one project
    # alone would hand it the whole week. A per-project view filters this.
    get "/schedule", ScheduleController, :index

    # The same subject read backwards: not a forecast but what the clocks
    # recorded. A separate endpoint rather than a flag, because a client that
    # could ask for both at once would get one shape carrying two kinds of
    # claim. This one *can* be scoped to a project -- the refusal above is
    # about arithmetic, and nothing about the past is computed that way.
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

    get "/ai_models", AIModelController, :index
    post "/ai_models/refresh", AIModelController, :refresh

    # OpenAI Codex subscription OAuth. Tokens never cross this API: the device
    # code is display-only and Pi's SDK persists the exchanged credential.
    get "/ai_auth/openai_codex", CodexAuthController, :status
    post "/ai_auth/openai_codex/device", CodexAuthController, :start
    post "/ai_auth/openai_codex/cancel", CodexAuthController, :cancel
    delete "/ai_auth/openai_codex", CodexAuthController, :logout

    get "/requirements", RequirementController, :overview
    post "/requirements", RequirementController, :create_unscoped
    post "/requirements/estimate", RequirementController, :estimate
    post "/requirements/:id/prioritize", RequirementController, :prioritize
    post "/requirements/:id/schedule", RequirementController, :schedule

    get "/requirements/:id", RequirementController, :show_by_id
    patch "/requirements/:id", RequirementController, :update_by_id

    resources "/projects", ProjectController,
      only: [:index, :show, :create, :update, :delete],
      param: "slug" do
      resources "/repos", ProjectRepoController, only: [:index, :show, :create, :update, :delete]

      resources "/requirements", RequirementController,
        only: [:index, :show, :create, :update, :delete]

      # Where a branch of this repository is on this machine, cloned or fetched
      # first if it is not there or has gone stale. The only door to the
      # workspace: nothing else tells a caller a path.
      post "/repos/:id/checkout", ProjectRepoController, :checkout

      # The same work, asked for by a person: queued, answered with the job.
      # See the controller for why the two are not one endpoint.
      post "/repos/:id/sync", ProjectRepoController, :sync

      # The backlog is a property of a project, so filing and browsing happen
      # here. Everything done *to* one task lives at `/tasks/:id` -- an agent
      # that pulled a task out of the pool holds its id and not the slug it
      # came from.
      get "/tasks/stats", TaskController, :stats
      resources "/tasks", TaskController, only: [:index, :create]
    end

    # How a Markdown body would be cut into blocks, without creating anything.
    # The split happens here, so this is where an author checks it.
    post "/documents/preview_blocks", DocumentController, :preview_blocks

    # What the `rinto://` links in a body point at: titles to preview, and
    # whether the target is still there. A POST for the same reason
    # `preview_blocks` is one -- a read whose input does not fit in a URL.
    post "/references/resolve", ReferenceController, :resolve

    # The other direction: everything whose text points at one thing. Keyed by
    # the canonical URI, so what a body cites and what is asked here are the
    # same string. There is deliberately no outbound counterpart -- a client
    # holds the body and can read its own references off it.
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

    # Adopting a scratch document as a formal one. A person's action, so it has
    # no counterpart in the agent CLI.
    post "/documents/:id/formalize", DocumentController, :formalize

    # A person's bookmark: pinned documents always sort first. Not a status,
    # and not something an author (or a model) gets to decide on the way past.
    post "/documents/:id/pin", DocumentController, :pin
    post "/documents/:id/unpin", DocumentController, :unpin

    # Correcting which project a document was filed under -- meant for one just
    # written into the wrong place, usually the default project an AI landed in
    # by not naming one. A person's action for the same reason `formalize` is,
    # and the only write to a document that is not a revision: the project is a
    # property of the document itself, not of anything it says.
    post "/documents/:id/refile", DocumentController, :refile

    # The breakdown somebody adopted becomes the work. A task document is
    # written from a topic, with the breakdown prompt shortcut; filing it is a
    # person's action, which is why it is here and not something the model did
    # on its way past. An action on the document because that is what it
    # consumes -- it comes out `applied` and cannot be filed a second time.
    post "/documents/:id/file_breakdown", DocumentController, :file_breakdown
    post "/documents/:id/tasks/sync", DocumentController, :sync_tasks

    patch "/documents/:id", DocumentController, :update

    resources "/documents", DocumentController, only: [:index, :show, :create, :delete] do
      resources "/revisions", DocumentRevisionController,
        only: [:index, :show, :create],
        param: "revision_id"

      # An agent writes through proposals, never straight to a revision: a
      # revision is what a person agreed to.
      resources "/proposals", BlockProposalController, only: [:index, :show, :create, :update]

      # Four verbs, and deliberately not one. Ticking a box is not a decision,
      # choosing between two versions is not publishing, and saying no is
      # something a person means rather than something that happens to a
      # proposal on its way past. `PATCH /proposals/:id` is the checkbox.
      post "/proposals/:id/adopt", BlockProposalController, :adopt
      post "/proposals/:id/unadopt", BlockProposalController, :unadopt
      post "/proposals/:id/reject", BlockProposalController, :reject
      get "/contentions", BlockProposalController, :contentions

      # The document as one topic sees it: its own proposals standing in, and
      # only the count of anyone else's.
      get "/conversations/:conversation_id/blocks", BlockProposalController, :blocks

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

      # The many-to-many between annotations and topics, derived from message
      # refs. No join table backs this.
      get "/annotations/:id/conversations", AnnotationController, :conversations
    end

    # Not nested under documents: a topic can span several documents, or none,
    # so it belongs to no document's URL space.
    resources "/conversations", ConversationController,
      only: [:index, :show, :create, :update, :delete] do
      # Append and read only -- a conversation records what happened.
      resources "/messages", MessageController, only: [:index, :show, :create]

      # Everything this topic has standing, across every document it touched.
      # The per-document listing answers the same question one document at a
      # time, which leaves a client to find out which documents to ask about --
      # and nothing but this could tell it.
      get "/proposals", ConversationController, :proposals
    end

    # Cooling is not archiving: the process goes, every message stays, and the
    # topic stays in the list. Archiving is DELETE, which cools first. There is
    # no matching "open" -- you cannot talk to a cold topic, so sending a
    # message is what heats one.
    post "/conversations/:id/close", ConversationController, :close

    # What a write has to look like: the shapes `create`, `update` and `split`
    # read. It belongs to no project and no task, and it sits ahead of
    # `resources` so that `schema` is not read as an id.
    get "/tasks/schema", TaskController, :schema

    # The pool, across every project. Capacity is one person's and spans all of
    # them -- `/schedule` says so by refusing to filter by project -- so "what
    # is there to pick up" is not a per-project question, and answering it by
    # walking the projects would leave the client to invent the merge order.
    get "/tasks", TaskController, :index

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

    # Direct model calls, one-shot rather than a conversation. A work item is
    # estimated itself; a summary is estimated as the work under it that still
    # has no value. Results write onto the task fields; a person who disagrees
    # PATCHes, and asking twice is allowed -- this is a helper for an empty
    # field, not an authority on what belongs in it.
    #
    # One endpoint taking `kind`, unlike the transitions above. Those are
    # events, and one route each is what stops a client inventing a transition
    # the domain refuses. Difficulty and time are not two events: they are one
    # operation putting a different question to the model.
    #
    # Answers with the *job*. Nothing records the asking: what a client does
    # next is listen on `task:{id}`, and `GET /jobs/{job_id}` is the way back
    # if it was not listening when the answer came.
    post "/tasks/:id/estimate", TaskController, :estimate

    # The only thing a client can ask about a background job, and the only
    # place anything about one is kept. `404` means pruned, which means over --
    # see `RintoPMO.Jobs`.
    get "/jobs/:id", JobController, :show

    resources "/attachments", AttachmentController, only: [:show, :create, :delete]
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

    resources "/repo_credentials", RepoCredentialController,
      only: [:index, :show, :create, :update, :delete]
  end

  # The same system over MCP, for agents that call tools instead of a CLI.
  #
  # Outside the `:api` pipeline on purpose: `:accepts ["json"]` would refuse the
  # event streams an MCP client may open, and `ActorToken` halts with its own
  # 401, hiding the `WWW-Authenticate` challenge MCP clients look for. The
  # servers authenticate the same token themselves; see `RintoPMOWeb.MCP.Caller`.
  #
  # One address per toolset, and the combined one under its own name rather
  # than at bare `/mcp`: `forward` matches by prefix, so a bare mount would
  # depend on declaration order to avoid swallowing the others.
  scope "/mcp" do
    forward "/architect", RintoPMOWeb.MCP.Servers.Architect,
      allowed_hosts: {Application, :fetch_env!, [:rinto_pmo_web, :mcp_allowed_hosts]}

    forward "/pm", RintoPMOWeb.MCP.Servers.ProductManager,
      allowed_hosts: {Application, :fetch_env!, [:rinto_pmo_web, :mcp_allowed_hosts]}

    forward "/dev", RintoPMOWeb.MCP.Servers.Developer,
      allowed_hosts: {Application, :fetch_env!, [:rinto_pmo_web, :mcp_allowed_hosts]}

    forward "/all", RintoPMOWeb.MCP.Servers.All,
      allowed_hosts: {Application, :fetch_env!, [:rinto_pmo_web, :mcp_allowed_hosts]}
  end
end
