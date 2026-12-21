defmodule RintoPMOWeb.V1.DocumentRevisionJSON do
  alias RintoPMO.Documents.DocumentBlock
  alias RintoPMO.Documents.DocumentRevision
  alias RintoPMOWeb.V1.DocumentContentJSON

  def index(%{revisions: revisions}) do
    %{data: Enum.map(revisions, &summary/1)}
  end

  def show(%{revision: revision, document: document}) do
    projection = DocumentContentJSON.projection(document)

    exact =
      if Map.has_key?(projection, :scope),
        do: Map.merge(data(revision), projection),
        else: data(revision)

    %{data: exact}
  end

  def show(%{revision: revision}), do: %{data: data(revision)}

  @doc "Returns the new revision and the IDs of the selected proposals it applied."
  def published(%{publication: publication}),
    do: %{data: data(publication.revision), meta: meta(publication)}

  def published_many(%{publications: publications}) do
    %{data: Enum.map(publications, &data(&1.revision)), meta: Enum.map(publications, &meta/1)}
  end

  defp meta(publication) do
    %{
      result: publication.result,
      document_id: publication.document_id,
      current_revision_id: publication.current_revision_id,
      accepted_proposal_ids: publication.accepted
    }
  end

  def summary(%DocumentRevision{} = revision) do
    %{
      id: revision.id,
      document_id: revision.document_id,
      parent_id: revision.parent_id,
      title: title(revision),
      creator_id: revision.creator_id,
      change_summary: revision.change_summary,
      inserted_at: revision.inserted_at
    }
  end

  def title(%DocumentRevision{blocks: [%DocumentBlock{role: :title, content: title} | _]}),
    do: title

  def title(%DocumentRevision{title: title}), do: title

  def data(%DocumentRevision{} = revision) do
    revision
    |> summary()
    |> Map.put(:blocks, blocks(revision))
  end

  defp blocks(%DocumentRevision{blocks: blocks}) when is_list(blocks) do
    Enum.map(blocks, &block_data/1)
  end

  defp blocks(%DocumentRevision{}), do: []

  defp block_data(%DocumentBlock{} = block) do
    %{
      block_id: block.block_id,
      actor_id: block.actor_id,
      content: block.content,
      position: block.position
    }
    |> maybe_role(block.role)
  end

  defp maybe_role(block, nil), do: block
  defp maybe_role(block, role), do: Map.put(block, :role, role)
end
