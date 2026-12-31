defmodule RintoPMO.Documents.OwnerPolicy do
  @moduledoc false

  import Ecto.Query
  require Logger

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Annotations.Annotation
  alias RintoPMO.Cases.Case
  alias RintoPMO.Documents.{Document, DocumentRevision}
  alias RintoPMO.Knowledge.{Fact, FactRevision}
  alias RintoPMO.References.Guard
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Lifecycle, Requirement}
  alias RintoPMO.Reviews.{Authority, Review, ReviewDocument}
  alias RintoPMO.Reviews.DocumentRevision, as: ReviewDocumentRevision

  @type owner_kind ::
          :native
          | :requirement_document
          | :draft_book
          | :fact
          | :habit
          | :requirement_body
          | :case

  @type owner :: %{
          kind: owner_kind(),
          document: Document.t(),
          parent: map() | struct() | nil
        }

  @type read_action ::
          :read_revision
          | :list_annotations
          | :get_annotation
          | :download_revision_attachment
          | :download_annotation_attachment

  @type write_action ::
          :create_annotation
          | :update_annotation
          | :delete_annotation
          | :create_reply
          | :update_reply
          | :delete_reply
          | :confirm_annotation
          | :unconfirm_annotation
          | :prepare_upload

  @web_only_writes [
    :update_annotation,
    :delete_annotation,
    :update_reply,
    :delete_reply,
    :confirm_annotation,
    :unconfirm_annotation,
    :prepare_upload
  ]

  @owner_union_sql """
  SELECT 'draft_book' AS kind, id FROM review_documents WHERE document_id = $1
  UNION ALL
  SELECT 'knowledge' AS kind, id FROM facts WHERE document_id = $1
  UNION ALL
  SELECT 'requirement_body' AS kind, id FROM requirements WHERE document_id = $1
  UNION ALL
  SELECT 'case' AS kind, id FROM cases WHERE document_id = $1
  """

  @spec resolve_owner(module(), binary()) ::
          {:ok, owner()} | {:error, :not_found | :content_integrity_error}
  def resolve_owner(repo, document_id) do
    with {:ok, id} <- cast_uuid(document_id),
         %Document{} = document <- repo.get(Document, id) do
      classify_document_owner(repo, document)
    else
      _ -> {:error, :not_found}
    end
  end

  defp classify_document_owner(repo, %Document{is_native: true, id: id} = doc) do
    if repo.exists?(from c in Case, where: c.document_id == ^id) do
      Logger.error("content integrity error: case references native document_id=#{id}")
      {:error, :content_integrity_error}
    else
      kind = if is_nil(doc.requirement_id), do: :native, else: :requirement_document
      {:ok, %{kind: kind, document: doc, parent: nil}}
    end
  end

  defp classify_document_owner(repo, %Document{is_native: false} = doc),
    do: resolve_dedicated_owner(repo, doc)

  defp resolve_dedicated_owner(repo, %Document{id: id} = document) do
    raw_id = Ecto.UUID.dump!(id)

    case repo.query!(@owner_union_sql, [raw_id]).rows do
      [] ->
        {:error, :not_found}

      [[owner_type, raw_owner_id]] ->
        owner_id = Ecto.UUID.load!(raw_owner_id)
        load_dedicated_parent(repo, document, owner_type, owner_id)

      rows ->
        Logger.error(
          "content integrity error: multiple owners for document_id=#{id} owners=#{inspect(Enum.map(rows, &hd/1))}"
        )

        {:error, :content_integrity_error}
    end
  end

  defp load_dedicated_parent(repo, document, "draft_book", item_id) do
    case repo.get(ReviewDocument, item_id) do
      %ReviewDocument{} = item ->
        case repo.get(Review, item.review_id) do
          %Review{} = review ->
            {:ok, %{kind: :draft_book, document: document, parent: %{review: review, item: item}}}

          nil ->
            {:error, :not_found}
        end

      nil ->
        {:error, :not_found}
    end
  end

  defp load_dedicated_parent(repo, document, "knowledge", fact_id) do
    case repo.get(Fact, fact_id) do
      %Fact{type: type} = fact when type in [:fact, :habit] ->
        {:ok, %{kind: type, document: document, parent: fact}}

      _ ->
        {:error, :not_found}
    end
  end

  defp load_dedicated_parent(repo, document, "requirement_body", req_id) do
    case repo.get(Requirement, req_id) do
      %Requirement{} = req ->
        {:ok, %{kind: :requirement_body, document: document, parent: req}}

      nil ->
        {:error, :not_found}
    end
  end

  defp load_dedicated_parent(repo, document, "case", case_id) do
    case repo.get(Case, case_id) do
      %Case{} = record ->
        {:ok, %{kind: :case, document: document, parent: record}}

      nil ->
        {:error, :not_found}
    end
  end

  @spec authorize_read(term(), binary(), binary(), read_action()) ::
          {:ok, map()} | {:error, atom()}
  def authorize_read(caller, document_id, revision_id, action) do
    with {:ok, auth} <- Authority.read(caller),
         {:ok, owner} <- resolve_owner(Repo, document_id),
         {:ok, target} <- resolve_revision(Repo, owner, revision_id),
         :ok <- check_version_visibility(auth, owner, target),
         :ok <- check_read_action(auth, owner, action) do
      {:ok, Map.merge(target, %{auth: auth, owner: owner})}
    end
  end

  @doc """
  Authorizes and reads direct labels for any document (native or dedicated).
  Performs an independent post-read recheck for MCP callers outside any snapshot.
  """
  @spec read_document_labels(term(), binary(), (binary() -> [map()])) ::
          {:ok, %{document_id: binary(), labels: [map()], writable: boolean()}}
          | {:error, atom()}
  def read_document_labels(caller, document_id, loader) when is_function(loader, 1) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- require_label_read_tool(auth),
         {:ok, owner} <- resolve_owner(Repo, document_id),
         :ok <- check_document_readable(auth, owner.kind) do
      labels = loader.(owner.document.id)
      writable = document_labels_writable?(auth, caller, owner)

      with :ok <- recheck_document_labels_read(caller, owner.document.id) do
        {:ok, %{document_id: owner.document.id, labels: labels, writable: writable}}
      end
    end
  end

  @doc """
  Authorizes and executes a direct document label mutation (`:bind` or `:unbind`)
  within the strict fixed lock order (`Actor -> Credential -> Host chain -> Document`).
  """
  @spec transact_document_label_write(
          term(),
          binary(),
          :bind | :unbind,
          (module(), owner() -> {:ok, {:changed | :unchanged, term()}} | {:error, term()}),
          keyword()
        ) :: {:ok, term()} | {:error, term()}
  def transact_document_label_write(caller, document_id, action, operation, opts \\ [])
      when action in [:bind, :unbind] and is_function(operation, 2) do
    error_mode = Keyword.get(opts, :error_mode, :rest)

    result =
      Repo.transact(fn repo ->
        with {:ok, auth} <- Authority.lock_caller(repo, caller),
             {:ok, initial_owner} <- resolve_owner(repo, document_id),
             {:ok, owner} <- lock_owner_chain(repo, initial_owner),
             :ok <- check_document_label_write_access(auth, caller, owner.kind, action),
             :ok <- check_writable(owner, error_mode),
             {:ok, {outcome, receipt}} <- operation.(repo, owner) do
          {:ok, {outcome, receipt}}
        end
      end)
      |> Guard.unwrap_error()

    case result do
      {:ok, {outcome, receipt}} when outcome in [:changed, :unchanged] ->
        finalize_document_label_write(caller, document_id, action, error_mode, outcome, receipt)

      error ->
        error
    end
  end

  defp finalize_document_label_write(_caller, _doc_id, _action, :rest, _outcome, receipt),
    do: {:ok, receipt}

  defp finalize_document_label_write(caller, doc_id, action, :mcp, outcome, receipt) do
    with {:ok, auth} <- Authority.read(caller),
         {:ok, owner} <- resolve_owner(Repo, doc_id),
         :ok <- check_document_label_write_access(auth, caller, owner.kind, action) do
      {:ok, receipt}
    else
      _ when outcome == :changed -> {:ok, %{result: "committed"}}
      _ -> {:error, :forbidden}
    end
  end

  defp require_label_read_tool(%{keys: :web}), do: :ok
  defp require_label_read_tool(auth), do: Authority.need(auth, "tool:document-get_labels")

  defp recheck_document_labels_read({:web, _, _}, _doc_id), do: :ok

  defp recheck_document_labels_read(caller, doc_id) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- require_label_read_tool(auth),
         {:ok, owner} <- resolve_owner(Repo, doc_id),
         :ok <- check_document_readable(auth, owner.kind) do
      :ok
    end
  end

  defp document_labels_writable?(auth, caller, owner) do
    domain_archive_error(owner.kind, owner.document, owner.parent) == :ok and
      (document_label_action_allowed?(auth, caller, owner.kind, :bind) or
         document_label_action_allowed?(auth, caller, owner.kind, :unbind))
  end

  defp check_document_label_write_access(auth, caller, :native, action) do
    if document_label_action_allowed?(auth, caller, :native, action),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp check_document_label_write_access(auth, caller, kind, action) do
    with :ok <- check_document_readable(auth, kind) do
      if document_label_action_allowed?(auth, caller, kind, action),
        do: :ok,
        else: {:error, :forbidden}
    end
  end

  defp document_label_action_allowed?(%{keys: :web}, _caller, _kind, _action), do: true

  defp document_label_action_allowed?(auth, caller, :native, action) do
    shared_tool = shared_label_write_tool(action)
    tool_published?(caller, shared_tool) and Authority.allowed?(auth, shared_tool)
  end

  defp document_label_action_allowed?(auth, caller, kind, action) do
    shared_tool = shared_label_write_tool(action)
    perm_key = domain_label_write_key(kind, action)

    tool_published?(caller, shared_tool) and
      tool_published?(caller, perm_key) and
      Authority.allowed?(auth, perm_key)
  end

  defp shared_label_write_tool(:bind), do: "tool:document-bind_label"
  defp shared_label_write_tool(:unbind), do: "tool:document-unbind_label"

  defp domain_label_write_key(:requirement_document, action),
    do: "permission:requirement-document_label_#{action}"

  defp domain_label_write_key(:requirement_body, action),
    do: "permission:requirement-document_label_#{action}"

  defp domain_label_write_key(:draft_book, action),
    do: "permission:draft_book-document_label_#{action}"

  defp domain_label_write_key(:fact, action), do: "permission:fact-document_label_#{action}"
  defp domain_label_write_key(:habit, action), do: "permission:habit-document_label_#{action}"
  defp domain_label_write_key(:case, action), do: "permission:case-document_label_#{action}"

  defp tool_published?({:web, _, _}, _key), do: true
  defp tool_published?({:mcp, _, _, published}, key), do: MapSet.member?(published, key)

  @doc false
  def document_readable?(%{keys: :web}, _kind), do: true

  def document_readable?(auth, kind) when kind in [:native, :requirement_document],
    do: native_document_readable?(auth)

  def document_readable?(auth, :requirement_body),
    do: Authority.allowed?(auth, "resource_template:rinto://requirement/{id}")

  def document_readable?(auth, :draft_book) do
    Authority.allowed?(auth, "resource_template:rinto://draft_book/{id}") or
      Authority.allowed?(auth, "tool:draft_book-show_document") or
      Authority.allowed?(auth, "tool:draft_book-list_documents")
  end

  def document_readable?(auth, type) when type in [:fact, :habit],
    do: knowledge_readable?(auth, type)

  def document_readable?(auth, :case) do
    Authority.allowed?(auth, "tool:case-show") or
      Authority.allowed?(auth, "resource_template:rinto://case/{id}")
  end

  defp check_document_readable(auth, kind) do
    if document_readable?(auth, kind), do: :ok, else: {:error, :not_found}
  end

  @spec recheck_read(term(), binary(), binary(), read_action()) :: :ok | {:error, atom()}
  def recheck_read(caller, document_id, revision_id, action) do
    with {:ok, _ctx} <- authorize_read(caller, document_id, revision_id, action), do: :ok
  end

  @spec transact_write(
          term(),
          binary(),
          binary(),
          write_action(),
          (module(), map() -> term()),
          keyword()
        ) ::
          {:ok, term()} | {:error, term()} | {:error, atom(), map()}
  def transact_write(caller, document_id, revision_id, action, operation, opts \\ [])
      when is_function(operation, 2) do
    error_mode = Keyword.get(opts, :error_mode, :rest)

    result =
      Repo.transact(fn repo ->
        with {:ok, auth} <- Authority.lock_caller(repo, caller),
             {:ok, initial_owner} <- resolve_owner(repo, document_id),
             {:ok, owner} <- lock_owner_chain(repo, initial_owner),
             {:ok, target} <- resolve_revision(repo, owner, revision_id),
             :ok <- check_version_visibility(auth, owner, target, error_mode),
             :ok <- check_write_action(auth, owner, action),
             :ok <- check_writable(owner, error_mode),
             {:ok, {outcome, receipt}} <-
               operation.(repo, Map.merge(target, %{auth: auth, owner: owner})) do
          {:ok, {outcome, receipt, owner.kind}}
        end
      end)
      |> Guard.unwrap_error()

    case result do
      {:ok, {outcome, _receipt, _kind}}
      when action in [:delete_annotation, :delete_reply] and outcome in [:changed, :unchanged] ->
        {:ok, :deleted}

      {:ok, {_outcome, receipt, _kind}} when action == :prepare_upload ->
        {:ok, receipt}

      {:ok, {outcome, receipt, _kind}} when outcome in [:changed, :unchanged] ->
        finalize_write_receipt(
          caller,
          document_id,
          revision_id,
          action,
          error_mode,
          outcome,
          receipt
        )

      error ->
        error
    end
  end

  defp finalize_write_receipt(caller, doc_id, rev_id, action, error_mode, outcome, receipt) do
    cond do
      post_commit_visible?(caller, doc_id, rev_id, action, error_mode) -> {:ok, receipt}
      outcome == :changed -> {:ok, :committed}
      true -> {:error, :forbidden}
    end
  end

  @spec origin_reader(module(), map(), owner()) :: (map() -> boolean())
  def origin_reader(repo, auth, %{kind: :draft_book, parent: %{item: item}}) do
    current_rev_id =
      repo.one(
        from r in ReviewDocumentRevision,
          where: r.document_id == ^item.id and r.version == ^item.version,
          select: r.document_revision_id
      )

    fn origin ->
      origin_rev_id = origin.revision_id

      revision_ok? =
        is_binary(origin_rev_id) and
          repo.exists?(
            from r in ReviewDocumentRevision,
              where:
                r.document_id == ^item.id and
                  r.content_document_id == ^item.document_id and
                  r.document_revision_id == ^origin_rev_id
          ) and
          draft_book_version_readable?(auth, origin_rev_id == current_rev_id)

      revision_ok? and
        (is_nil(origin.annotation_id) or
           Authority.allowed?(auth, "tool:draft_book-list_annotations"))
    end
  end

  def origin_reader(repo, auth, %{kind: type, parent: %Fact{} = fact})
      when type in [:fact, :habit] do
    fn origin ->
      origin_rev_id = origin.revision_id

      revision_ok? =
        is_binary(origin_rev_id) and
          repo.exists?(
            from r in FactRevision,
              where:
                r.fact_id == ^fact.id and
                  r.content_document_id == ^fact.document_id and
                  r.document_revision_id == ^origin_rev_id
          ) and
          knowledge_readable?(auth, type)

      revision_ok? and
        (is_nil(origin.annotation_id) or
           Authority.allowed?(auth, "tool:#{type}-list_annotations"))
    end
  end

  def origin_reader(repo, auth, %{kind: :requirement_body, parent: %Requirement{} = req}) do
    head_rev_id = latest_revision_id(repo, req.document_id)

    fn origin ->
      origin_rev_id = origin.revision_id

      revision_ok? =
        is_binary(origin_rev_id) and
          repo.exists?(
            from r in DocumentRevision,
              where: r.document_id == ^req.document_id and r.id == ^origin_rev_id
          ) and
          requirement_version_readable?(auth, origin_rev_id == head_rev_id)

      revision_ok? and
        (is_nil(origin.annotation_id) or
           Authority.allowed?(auth, "tool:requirement-list_annotations"))
    end
  end

  def origin_reader(repo, auth, %{kind: :case, parent: %Case{} = record}) do
    fn origin ->
      web_human?(auth) and
        is_binary(origin.revision_id) and
        repo.exists?(
          from r in DocumentRevision,
            where: r.document_id == ^record.document_id and r.id == ^origin.revision_id
        ) and
        (is_nil(origin.annotation_id) or
           repo.exists?(
             from a in Annotation,
               where:
                 a.id == ^origin.annotation_id and
                   a.document_id == ^record.document_id and
                   a.revision_id == ^origin.revision_id and
                   is_nil(a.change_snapshot_id)
           ))
    end
  end

  def origin_reader(_repo, _auth, _owner), do: fn _origin -> false end

  @doc """
  Host-level policy deciding whether an owner kind allows toggling `locked`
  between direct and manual proposal modes. Dedicated real hosts (DraftBook,
  Fact, Habit, Requirement body, Case) currently disallow lock toggling at the
  policy boundary; the publication kernel itself stays host-agnostic.
  """
  @spec lock_mode_allowed?(owner_kind()) :: boolean()
  def lock_mode_allowed?(:native), do: true
  def lock_mode_allowed?(_kind), do: false

  def native_kind?(kind) when kind in [:native, :requirement_document], do: true
  def native_kind?(_), do: false

  # ---------------------------------------------------------------------------
  # Locking (strict fixed lock order matching existing domain writers)
  # ---------------------------------------------------------------------------

  defp lock_owner_chain(repo, %{kind: kind, document: %Document{id: doc_id}})
       when kind in [:native, :requirement_document] do
    case repo.one(from d in Document, where: d.id == ^doc_id and d.is_native, lock: "FOR UPDATE") do
      %Document{} = doc ->
        if repo.exists?(from c in Case, where: c.document_id == ^doc_id) do
          Logger.error("content integrity error: case references native document_id=#{doc_id}")
          {:error, :content_integrity_error}
        else
          locked_kind = if is_nil(doc.requirement_id), do: :native, else: :requirement_document
          {:ok, %{kind: locked_kind, document: doc, parent: nil}}
        end

      nil ->
        {:error, :not_found}
    end
  end

  defp lock_owner_chain(repo, %{
         kind: :draft_book,
         document: %Document{id: doc_id},
         parent: %{review: %Review{id: review_id}, item: %ReviewDocument{id: item_id}}
       }) do
    with %Review{} = review <-
           repo.one(from r in Review, where: r.id == ^review_id, lock: "FOR UPDATE"),
         %ReviewDocument{} = item <-
           repo.one(
             from d in ReviewDocument,
               where: d.id == ^item_id and d.review_id == ^review_id and d.document_id == ^doc_id,
               lock: "FOR UPDATE"
           ),
         %Document{} = doc <- lock_dedicated_document(repo, doc_id) do
      {:ok, %{kind: :draft_book, document: doc, parent: %{review: review, item: item}}}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp lock_owner_chain(repo, %{
         kind: type,
         document: %Document{id: doc_id},
         parent: %Fact{id: fact_id}
       })
       when type in [:fact, :habit] do
    with %Fact{} = fact <-
           repo.one(
             from f in Fact,
               where: f.id == ^fact_id and f.type == ^type and f.document_id == ^doc_id,
               lock: "FOR UPDATE"
           ),
         %Document{} = doc <- lock_dedicated_document(repo, doc_id) do
      {:ok, %{kind: type, document: doc, parent: fact}}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp lock_owner_chain(repo, %{
         kind: :requirement_body,
         document: %Document{id: doc_id},
         parent: %Requirement{id: req_id}
       }) do
    with :ok <- Lifecycle.lock_tree(),
         %Requirement{} = req <-
           repo.one(
             from r in Requirement,
               where: r.id == ^req_id and r.document_id == ^doc_id,
               lock: "FOR UPDATE"
           ),
         %Document{} = doc <- lock_dedicated_document(repo, doc_id) do
      {:ok, %{kind: :requirement_body, document: doc, parent: req}}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp lock_owner_chain(repo, %{
         kind: :case,
         document: %Document{id: doc_id},
         parent: %Case{id: case_id}
       }) do
    with %Case{} = record <-
           repo.one(
             from c in Case,
               where: c.id == ^case_id and c.document_id == ^doc_id,
               lock: "FOR UPDATE"
           ),
         %Document{} = doc <- lock_dedicated_document(repo, doc_id) do
      {:ok, %{kind: :case, document: doc, parent: record}}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp lock_dedicated_document(repo, doc_id) do
    case repo.one(
           from d in Document,
             where: d.id == ^doc_id and not d.is_native,
             lock: "FOR UPDATE"
         ) do
      %Document{} = doc ->
        raw_id = Ecto.UUID.dump!(doc_id)

        case repo.query!(@owner_union_sql, [raw_id]).rows do
          [_single] ->
            doc

          [] ->
            {:error, :not_found}

          rows ->
            Logger.error(
              "content integrity error: multiple owners for document_id=#{doc_id} owners=#{inspect(Enum.map(rows, &hd/1))}"
            )

            {:error, :content_integrity_error}
        end

      nil ->
        {:error, :not_found}
    end
  end

  # ---------------------------------------------------------------------------
  # Revision binding
  # ---------------------------------------------------------------------------

  defp resolve_revision(repo, %{kind: :draft_book, document: doc, parent: %{item: item}}, rev_id) do
    with {:ok, rid} <- cast_uuid(rev_id),
         %ReviewDocumentRevision{} = biz_rev <-
           repo.get_by(ReviewDocumentRevision,
             document_id: item.id,
             content_document_id: doc.id,
             document_revision_id: rid
           ),
         %DocumentRevision{} = physical <- fetch_physical_revision(repo, doc.id, rid) do
      {:ok,
       %{
         revision: physical,
         business_revision: biz_rev,
         current?: biz_rev.version == item.version
       }}
    else
      _ -> {:error, :not_found}
    end
  end

  defp resolve_revision(repo, %{kind: type, document: doc, parent: %Fact{} = fact}, rev_id)
       when type in [:fact, :habit] do
    with {:ok, rid} <- cast_uuid(rev_id),
         %FactRevision{} = biz_rev <-
           repo.get_by(FactRevision,
             fact_id: fact.id,
             content_document_id: doc.id,
             document_revision_id: rid
           ),
         %DocumentRevision{} = physical <- fetch_physical_revision(repo, doc.id, rid) do
      {:ok,
       %{
         revision: physical,
         business_revision: biz_rev,
         current?: biz_rev.id == fact.current_revision_id
       }}
    else
      _ -> {:error, :not_found}
    end
  end

  defp resolve_revision(repo, %{kind: kind, document: doc}, rev_id)
       when kind in [:native, :requirement_document, :requirement_body, :case] do
    with {:ok, rid} <- cast_uuid(rev_id),
         %DocumentRevision{} = physical <- fetch_physical_revision(repo, doc.id, rid) do
      current? = if kind in [:requirement_body, :case], do: physical.is_latest, else: true
      {:ok, %{revision: physical, business_revision: nil, current?: current?}}
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_physical_revision(repo, document_id, revision_id) do
    repo.one(
      from r in DocumentRevision,
        where: r.document_id == ^document_id and r.id == ^revision_id,
        preload: :blocks
    )
  end

  defp latest_revision_id(repo, document_id) do
    repo.one(
      from r in DocumentRevision,
        where: r.document_id == ^document_id and r.is_latest,
        select: r.id
    )
  end

  # ---------------------------------------------------------------------------
  # Visibility & Authorization (anti-enumeration: version visibility -> 404; action -> 403)
  # ---------------------------------------------------------------------------

  defp check_version_visibility(auth, owner, target, error_mode \\ :rest)

  defp check_version_visibility(%{keys: :web}, _owner, _target, _error_mode), do: :ok

  defp check_version_visibility(auth, %{kind: kind}, _target, _error_mode)
       when kind in [:native, :requirement_document] do
    if native_document_readable?(auth), do: :ok, else: {:error, :not_found}
  end

  defp check_version_visibility(auth, %{kind: :draft_book}, %{current?: current?}, error_mode) do
    cond do
      draft_book_version_readable?(auth, current?) -> :ok
      current? and error_mode == :mcp -> {:error, :forbidden}
      true -> {:error, :not_found}
    end
  end

  defp check_version_visibility(auth, %{kind: type}, _target, _error_mode)
       when type in [:fact, :habit] do
    if knowledge_readable?(auth, type), do: :ok, else: {:error, :not_found}
  end

  defp check_version_visibility(auth, %{kind: :requirement_body}, %{current?: current?}, _mode) do
    if requirement_version_readable?(auth, current?), do: :ok, else: {:error, :not_found}
  end

  defp check_version_visibility(auth, %{kind: :case}, %{current?: current?}, _mode) do
    if case_version_readable?(auth, current?), do: :ok, else: {:error, :not_found}
  end

  defp check_read_action(auth, %{kind: :case}, :read_revision) do
    if web_human?(auth) or auth.keys != :web, do: :ok, else: {:error, :forbidden}
  end

  defp check_read_action(auth, %{kind: :case}, _action) do
    if web_human?(auth), do: :ok, else: {:error, :forbidden}
  end

  defp check_read_action(%{keys: :web}, _owner, _action), do: :ok
  defp check_read_action(_auth, _owner, :read_revision), do: :ok

  defp check_read_action(auth, %{kind: kind}, :list_annotations) do
    Authority.need(auth, annotation_list_key(kind))
  end

  defp check_read_action(auth, %{kind: kind}, :get_annotation)
       when kind in [:native, :requirement_document] do
    if Authority.allowed?(auth, "tool:document-list_annotations") or
         Authority.allowed?(auth, "tool:document-get_annotation"),
       do: :ok,
       else: {:error, :forbidden}
  end

  defp check_read_action(auth, %{kind: kind}, :get_annotation) do
    Authority.need(auth, annotation_list_key(kind))
  end

  defp check_read_action(auth, _owner, :download_revision_attachment) do
    Authority.need(auth, "tool:attachment_download_url")
  end

  defp check_read_action(auth, %{kind: kind}, :download_annotation_attachment) do
    with :ok <- Authority.need(auth, "tool:attachment_download_url") do
      Authority.need(auth, annotation_list_key(kind))
    end
  end

  defp check_write_action(auth, %{kind: :case}, _action) do
    if web_human?(auth), do: :ok, else: {:error, :forbidden}
  end

  defp check_write_action(%{keys: :web}, _owner, _action), do: :ok

  defp check_write_action(_auth, _owner, action) when action in @web_only_writes,
    do: {:error, :forbidden}

  defp check_write_action(auth, %{kind: kind}, :create_annotation) do
    Authority.need(auth, annotation_create_key(kind))
  end

  defp check_write_action(auth, %{kind: kind}, :create_reply) do
    Authority.need(auth, annotation_reply_key(kind))
  end

  defp check_writable(%{kind: kind, document: doc, parent: parent}, error_mode) do
    case domain_archive_error(kind, doc, parent) do
      :ok ->
        :ok

      {:error, domain_code} ->
        if error_mode == :mcp,
          do: {:error, domain_code},
          else: {:error, :document_read_only}
    end
  end

  defp domain_archive_error(_kind, %Document{archived_at: ts}, _parent) when not is_nil(ts),
    do: {:error, :document_read_only}

  defp domain_archive_error(:draft_book, _doc, %{review: %Review{archived_at: ts}})
       when not is_nil(ts),
       do: {:error, :review_archived}

  defp domain_archive_error(:fact, _doc, %Fact{archived_at: ts}) when not is_nil(ts),
    do: {:error, :fact_archived}

  defp domain_archive_error(:habit, _doc, %Fact{archived_at: ts}) when not is_nil(ts),
    do: {:error, :habit_archived}

  defp domain_archive_error(:requirement_body, _doc, %Requirement{archived_at: ts})
       when not is_nil(ts),
       do: {:error, :requirement_read_only}

  defp domain_archive_error(_kind, _doc, _parent), do: :ok

  defp post_commit_visible?(caller, document_id, revision_id, action, :mcp)
       when action in [:create_annotation, :create_reply] do
    with {:ok, auth} <- Authority.read(caller),
         {:ok, owner} <- resolve_owner(Repo, document_id),
         {:ok, target} <- resolve_revision(Repo, owner, revision_id),
         :ok <- check_version_visibility(auth, owner, target),
         :ok <- check_write_action(auth, owner, action) do
      true
    else
      _ -> false
    end
  end

  defp post_commit_visible?(caller, document_id, revision_id, _action, _error_mode) do
    match?({:ok, _}, authorize_read(caller, document_id, revision_id, :get_annotation))
  end

  defp web_human?(%{keys: :web, actor: %Actor{kind: :human}}), do: true
  defp web_human?(_), do: false

  defp native_document_readable?(auth) do
    Authority.allowed?(auth, "tool:document-get_content") or
      Authority.allowed?(auth, "tool:document-show") or
      Authority.allowed?(auth, "resource_template:rinto://document/{id}")
  end

  defp draft_book_version_readable?(auth, current?) do
    Authority.allowed?(auth, "tool:draft_book-get_revision") or
      (current? and Authority.allowed?(auth, "tool:draft_book-show_document"))
  end

  defp knowledge_readable?(auth, type) do
    Authority.allowed?(auth, "tool:#{type}-show") or
      Authority.allowed?(auth, "resource_template:rinto://#{type}/{id}")
  end

  defp requirement_version_readable?(auth, current?) do
    Authority.allowed?(auth, "tool:requirement-get_revision") or
      (current? and Authority.allowed?(auth, "resource_template:rinto://requirement/{id}"))
  end

  defp case_version_readable?(auth, current?) do
    Authority.allowed?(auth, "tool:case-get_revision") or
      (current? and
         (Authority.allowed?(auth, "tool:case-show") or
            Authority.allowed?(auth, "resource_template:rinto://case/{id}")))
  end

  defp annotation_list_key(kind) when kind in [:native, :requirement_document],
    do: "tool:document-list_annotations"

  defp annotation_list_key(:draft_book), do: "tool:draft_book-list_annotations"
  defp annotation_list_key(:fact), do: "tool:fact-list_annotations"
  defp annotation_list_key(:habit), do: "tool:habit-list_annotations"
  defp annotation_list_key(:requirement_body), do: "tool:requirement-list_annotations"

  defp annotation_create_key(kind) when kind in [:native, :requirement_document],
    do: "tool:document-create_annotation"

  defp annotation_create_key(:draft_book), do: "tool:draft_book-create_annotation"
  defp annotation_create_key(:fact), do: "tool:fact-create_annotation"
  defp annotation_create_key(:habit), do: "tool:habit-create_annotation"
  defp annotation_create_key(:requirement_body), do: "tool:requirement-create_annotation"

  defp annotation_reply_key(kind) when kind in [:native, :requirement_document],
    do: "tool:document-reply_annotation"

  defp annotation_reply_key(:draft_book), do: "tool:draft_book-reply_annotation"
  defp annotation_reply_key(:fact), do: "tool:fact-reply_annotation"
  defp annotation_reply_key(:habit), do: "tool:habit-reply_annotation"
  defp annotation_reply_key(:requirement_body), do: "tool:requirement-reply_annotation"

  defp cast_uuid(value) when is_binary(value) and byte_size(value) == 36, do: UUIDv7.cast(value)
  defp cast_uuid(_), do: :error
end
