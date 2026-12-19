defmodule RintoPMOWeb.MCP.ResourceDetails do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Annotations.Annotation
  alias RintoPMO.{Cases, Documents, Repo, Requirements, Reviews}
  alias RintoPMO.Documents.{Document, DocumentBlock, Revisions, WorkingCopies}
  alias RintoPMO.Knowledge.{Facts, Habits, Labels, SkillRevisions}
  alias RintoPMO.Requirements.{Requirement, Tracking}
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{CaseContextBudget, ResourceAddress}
  alias RintoPMOWeb.V1.{AnnotationJSON, RequirementJSON}

  @knowledge %{"fact" => Facts, "habit" => Habits}

  # These projections are reached only through an authorized resource template.
  def read("requirement", id, _parent, _selectors, _context) do
    requirement = Repo.get!(Requirement, id)

    with {:ok, tracking} <- Tracking.summary(id),
         {:ok, labels} <- Requirements.list_labels(id) do
      detail =
        requirement
        |> Map.take(
          ~w(id parent_id title description priority status status_sequence archived_at)a
        )
        |> Map.put(:tracking, tracking)
        |> Map.put(:labels, labels)
        |> Map.put(
          :multica_issues,
          RequirementJSON.issue_references(Requirements.list_multica_issues(requirement))
        )

      {:ok, detail}
    end
  end

  def read("draft_book", id, _parent, _selectors, _context) do
    book =
      id
      |> Reviews.get_review!()
      |> Map.take(~w(id title description status archived_at meta)a)

    directory = Enum.map(Reviews.list_documents(id), &Map.take(&1, [:id, :title, :version]))
    {:ok, Map.put(book, :documents, directory)}
  end

  def read("document", id, _parent, _selectors, _context) do
    Repo.transact(fn repo ->
      {document, revision} = Documents.locked_head(repo, %Document{id: id}, "FOR SHARE")

      with_document_labels(document, %{
        id: id,
        title: revision.title,
        revision_id: revision.id,
        markdown: Enum.map_join(revision.blocks, "\n\n", & &1.content)
      })
    end)
  end

  def read("block", id, parent, _selectors, _context) do
    query =
      from(b in DocumentBlock,
        join: r in subquery(Revisions.latest()),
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
    with {:ok, annotation} <- check_owner(Repo.get(Annotation, id), parent) do
      annotation = Repo.preload(annotation, :replies)
      {:ok, AnnotationJSON.show(%{annotation: annotation}).data}
    end
  end

  def read("proposal", id, parent, _selectors, _context) do
    document = if parent, do: Repo.get!(Document, parent)

    with {:ok, %{"document_id" => owner} = detail} <- WorkingCopies.show(document, id),
         true <- not is_nil(document) or Repo.exists?(from(d in Document, where: d.id == ^owner)) do
      {:ok, detail}
    else
      false -> {:error, :not_found}
      {:error, :proposal_expired, _} -> {:error, :not_found}
    end
  end

  def read("skill", id, _parent, selectors, _context) do
    SkillRevisions.show(Map.put(selectors, :id, id))
  end

  def read("case", id, _parent, _selectors, context) do
    canonical_uri = ResourceAddress.uri("case", id)

    serializer_opts = [
      protocol_version: context.negotiated_protocol_version,
      server: context.server
    ]

    Cases.show(id)
    |> KnowledgeAPI.within_resource_budget(
      :case_result_too_large,
      canonical_uri,
      serializer_opts
    )
  end

  def read(type, id, _parent, selectors, context) when is_map_key(@knowledge, type) do
    serializer_opts = [
      protocol_version: context.negotiated_protocol_version,
      server: context.server
    ]

    with {:ok, detail} <-
           Map.fetch!(@knowledge, type).mcp_show(Map.put(selectors, :id, id))
           |> KnowledgeAPI.within_budget(:knowledge_result_too_large, serializer_opts) do
      kind = if type == "fact", do: :fact, else: :habit
      {:ok, CaseContextBudget.attach_to_resource(kind, id, selectors, detail, context)}
    end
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
