defmodule RintoPMOWeb.MCP.ResourceDetails do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Annotations.Annotation
  alias RintoPMO.Cases.Reads

  alias RintoPMO.Documents.{
    ChangeSnapshot,
    Document,
    DocumentBlock,
    DocumentRevision,
    Revisions,
    Scope,
    WorkingCopies
  }

  alias RintoPMO.Knowledge.Labels
  alias RintoPMO.{MCPCredentials, Repo, Requirements, Reviews}
  alias RintoPMO.Requirements.{Body, Tracking}
  alias RintoPMO.Reviews.Authority
  alias RintoPMOWeb.MCP.{Caller, CaseTools, KnowledgeRead}
  alias RintoPMOWeb.RequirementContentPage
  alias RintoPMOWeb.V1.{AnnotationJSON, DocumentContentJSON, RequirementJSON}

  @knowledge %{"fact" => :fact, "habit" => :habit}
  @draft_book_resource_max_bytes 24_576

  # These projections are reached only through an authorized resource template.
  def read("requirement", id, _parent, %{page: "content"} = selectors, context),
    do: RequirementContentPage.mcp(context, id, selectors[:cursor])

  def read("requirement", id, _parent, _selectors, %{auth: auth}) do
    with {:ok, requirement} <- Requirements.read_requirement(id),
         {:ok, tracking} <- Tracking.summary(id),
         {:ok, labels} <- Requirements.list_labels(id),
         {:ok, _} <-
           MCPCredentials.current_grant(auth.credential_id, auth.actor_id, Body.current_grant()) do
      detail =
        requirement
        |> Map.take(
          ~w(id parent_id title description priority status status_sequence archived_at content_source body_revision_id)a
        )
        |> Map.put(:blocks, requirement.body_blocks)
        |> Map.put(:tracking, tracking)
        |> Map.put(:labels, labels)
        |> Map.put(
          :multica_issues,
          RequirementJSON.issue_references(Requirements.list_multica_issues(requirement))
        )
        |> maybe_requirement_content_ref(requirement)

      RequirementContentPage.inline_mcp(detail)
    end
  end

  def read("draft_book", id, _parent, _selectors, context) do
    caller = Caller.document_caller(context)

    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, "resource_template:rinto://draft_book/{id}"),
         include_labels = Authority.allowed?(auth, "tool:document-get_labels"),
         labels_status = if(include_labels, do: "included", else: "unauthorized"),
         {:ok, %{review: review, items: documents}} <-
           Reviews.list_book_documents(id, include_labels: include_labels),
         {:ok, payload} <-
           build_draft_book_resource(review, documents, include_labels, labels_status),
         {:ok, latest} <- Authority.read(caller),
         :ok <- Authority.need(latest, "resource_template:rinto://draft_book/{id}"),
         :ok <-
           if(include_labels,
             do: Authority.need(latest, "tool:document-get_labels"),
             else: :ok
           ) do
      {:ok, payload}
    end
  end

  def read("document", id, _parent, _selectors, context) do
    read_with_document_labels(context, "resource_template:rinto://document/{id}", fn repo ->
      case Scope.locked_head(repo, id, :read) do
        {:ok, document, revision} -> {:ok, document, document_body(document, revision)}
        {:error, {:not_found, %{}}} -> {:error, :not_found}
      end
    end)
  end

  def read("block", id, parent, _selectors, _context) do
    query =
      from(b in DocumentBlock,
        join: r in subquery(Revisions.ordinary_latest()),
        on: r.id == b.revision_id,
        where: b.block_id == ^id,
        select: %{
          id: b.block_id,
          document_id: r.document_id,
          revision_id: r.id,
          content: b.content
        }
      )

    check_owner(Repo.one(query), parent)
  end

  def read("annotation", id, parent, _selectors, _context) do
    annotation =
      Repo.one(
        from(a in Annotation,
          join: d in Document,
          on: d.id == a.document_id and d.is_native,
          left_join: r in DocumentRevision,
          on: r.document_id == d.id and r.id == a.revision_id,
          left_join: s in ChangeSnapshot,
          on: s.document_id == d.id and s.id == a.change_snapshot_id,
          where:
            a.id == ^id and (is_nil(a.revision_id) or not is_nil(r.id)) and
              (is_nil(a.change_snapshot_id) or not is_nil(s.id))
        )
      )

    with {:ok, annotation} <- check_owner(annotation, parent) do
      annotation = Repo.preload(annotation, :replies)
      {:ok, AnnotationJSON.show(%{annotation: annotation}).data}
    end
  end

  def read("proposal", id, parent, _selectors, _context) do
    documents = from(d in Document, where: d.is_native)
    document = if parent, do: Repo.get!(documents, parent)

    with {:ok, %{"document_id" => owner} = detail} <- WorkingCopies.show(document, id),
         true <- not is_nil(document) or Repo.exists?(where(documents, [d], d.id == ^owner)) do
      {:ok, detail}
    else
      false -> {:error, :not_found}
      {:error, code, _} when code in [:not_found, :proposal_expired] -> {:error, :not_found}
    end
  end

  def read(type, id, _parent, selectors, context) when is_map_key(@knowledge, type) do
    KnowledgeRead.template(Map.fetch!(@knowledge, type), id, selectors, context)
  end

  def read("case", id, _parent, selectors, context),
    do: Reads.show(CaseTools.access(context), id, selectors[:scope], include_content_ref: true)

  defp document_body(document, revision) do
    %{document: document, revision: revision, current_revision_id: revision.id}
    |> DocumentContentJSON.content(false)
    |> Map.put(:id, document.id)
  end

  @doc false
  def read_with_document_labels(context, entry_key, reader) do
    caller = optional_document_caller(context)

    with {:ok, extended_allowed?} <- precheck_document_read(caller, entry_key) do
      result = read_document_tx(reader, extended_allowed?)
      recheck_document_read(caller, entry_key, result)
    end
  end

  defp read_document_tx(reader, extended_allowed?) do
    Repo.transact(fn repo ->
      with {:ok, document, detail} <- reader.(repo) do
        attach_document_labels(repo, document, detail, extended_allowed?)
      end
    end)
  end

  defp precheck_document_read(nil, _entry_key), do: {:ok, false}

  defp precheck_document_read(caller, entry_key) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Authority.need(auth, entry_key) do
      {:ok, Authority.allowed?(auth, "tool:document-get_labels")}
    end
  end

  defp recheck_document_read(nil, _entry_key, {:ok, {_mode, payload}}), do: {:ok, payload}

  defp recheck_document_read(caller, entry_key, {:ok, {mode, payload}}) do
    with {:ok, latest} <- Authority.read(caller),
         :ok <- Authority.need(latest, entry_key),
         :ok <-
           if(mode == :extended,
             do: Authority.need(latest, "tool:document-get_labels"),
             else: :ok
           ) do
      {:ok, payload}
    end
  end

  defp recheck_document_read(_caller, _entry_key, error), do: error

  defp attach_document_labels(
         repo,
         %Document{id: id, archived_at: nil, requirement_id: nil},
         detail,
         _extended_allowed?
       ) do
    labels = Labels.list_document_labels(repo, id)
    {:ok, {:standard, Map.put(detail, :labels, labels)}}
  end

  defp attach_document_labels(repo, %Document{id: id}, detail, true) do
    labels = Labels.list_document_labels(repo, id)
    {:ok, {:extended, Map.put(detail, :labels, labels)}}
  end

  defp attach_document_labels(_repo, %Document{}, detail, false) do
    {:ok, {:standard, Map.put(detail, :labels_status, "unauthorized")}}
  end

  defp optional_document_caller(%{auth: %{actor_id: _, credential_id: _}, server: _} = ctx),
    do: Caller.document_caller(ctx)

  defp optional_document_caller(_ctx), do: nil

  defp build_draft_book_resource(review, documents, include_labels, labels_status) do
    book = Map.take(review, ~w(id title description status archived_at meta)a)

    fields =
      if include_labels,
        do: [:id, :title, :version, :content_document_id, :content_labels],
        else: [:id, :title, :version, :content_document_id]

    payload =
      book
      |> Map.put(:documents, Enum.map(documents, &Map.take(&1, fields)))
      |> Map.put(:content_labels_status, labels_status)

    if byte_size(JSON.encode!(payload)) <= @draft_book_resource_max_bytes,
      do: {:ok, payload},
      else: {:error, :content_result_too_large}
  end

  defp maybe_requirement_content_ref(
         detail,
         %{document_id: doc_id, body_revision_id: rev_id}
       )
       when is_binary(doc_id) and is_binary(rev_id) do
    Map.merge(detail, %{content_document_id: doc_id, document_revision_id: rev_id})
  end

  defp maybe_requirement_content_ref(detail, _), do: detail

  defp check_owner(%{document_id: owner} = item, parent) when is_nil(parent) or parent == owner,
    do: {:ok, item}

  defp check_owner(_missing_or_wrong_owner, _parent), do: {:error, :not_found}
end
