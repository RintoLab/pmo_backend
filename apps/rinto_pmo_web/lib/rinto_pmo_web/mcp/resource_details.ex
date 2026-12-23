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

  alias RintoPMO.Knowledge.{Labels, SkillRevisions}
  alias RintoPMO.{MCPCredentials, Repo, Requirements, Reviews}
  alias RintoPMO.Requirements.{Body, Tracking}
  alias RintoPMOWeb.MCP.{CaseTools, KnowledgeRead}
  alias RintoPMOWeb.RequirementContentPage
  alias RintoPMOWeb.V1.{AnnotationJSON, DocumentContentJSON, RequirementJSON}

  @knowledge %{"fact" => :fact, "habit" => :habit}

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

      RequirementContentPage.inline_mcp(detail)
    end
  end

  def read("draft_book", id, _parent, _selectors, _context) do
    book =
      id
      |> Reviews.get_review!()
      |> Map.take(~w(id title description status archived_at meta)a)

    with {:ok, documents} <- Reviews.directory(id) do
      directory = Enum.map(documents, &Map.take(&1, [:id, :title, :version]))
      {:ok, Map.put(book, :documents, directory)}
    end
  end

  def read("document", id, _parent, _selectors, _context) do
    Repo.transact(fn repo ->
      case Scope.locked_head(repo, id, :read) do
        {:ok, document, revision} ->
          with_document_labels(document, document_body(document, revision))

        {:error, {:not_found, %{}}} ->
          {:error, :not_found}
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

  def read("skill", id, _parent, selectors, _context) do
    SkillRevisions.show(Map.put(selectors, :id, id))
  end

  def read(type, id, _parent, selectors, context) when is_map_key(@knowledge, type) do
    KnowledgeRead.template(Map.fetch!(@knowledge, type), id, selectors, context)
  end

  def read("case", id, _parent, selectors, context),
    do: Reads.show(CaseTools.access(context), id, selectors[:scope])

  defp document_body(%{content_format: :legacy} = document, revision) do
    %{
      id: document.id,
      title: revision.title,
      revision_id: revision.id,
      markdown: Enum.map_join(revision.blocks, "\n\n", & &1.content)
    }
  end

  defp document_body(document, revision) do
    %{document: document, revision: revision, current_revision_id: revision.id}
    |> DocumentContentJSON.content(false)
    |> Map.put(:id, document.id)
  end

  # Both callers hold the document row lock; do not query stale bindings for
  # documents outside the independent library.
  def with_document_labels(%Document{id: id, archived_at: nil, requirement_id: nil}, detail) do
    with {:ok, labels} <- Labels.list_for(:document, id),
         do: {:ok, Map.put(detail, :labels, labels)}
  end

  def with_document_labels(%Document{}, detail),
    do: {:ok, Map.put(detail, :labels_status, "not_applicable")}

  defp check_owner(%{document_id: owner} = item, parent) when is_nil(parent) or parent == owner,
    do: {:ok, item}

  defp check_owner(_missing_or_wrong_owner, _parent), do: {:error, :not_found}
end
