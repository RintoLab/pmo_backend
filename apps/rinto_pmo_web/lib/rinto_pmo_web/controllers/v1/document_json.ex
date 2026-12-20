defmodule RintoPMOWeb.V1.DocumentJSON do
  alias RintoPMO.Documents.Document
  alias RintoPMOWeb.V1.{DocumentContentJSON, DocumentRevisionJSON}

  def index(%{documents: documents}) do
    %{data: Enum.map(documents, &summary/1)}
  end

  def library(%{total: total} = page), do: Map.put(index(page), :total, total)

  def show(%{document: document}) do
    %{data: data(document)}
  end

  def preview_blocks(%{contents: contents}) do
    blocks =
      contents
      |> Enum.with_index()
      |> Enum.map(fn {content, position} -> %{position: position, content: content} end)

    %{data: %{blocks: blocks}}
  end

  @doc false
  def summary(%Document{} = document) do
    shared = %{
      id: document.id,
      archived_at: document.archived_at,
      pin: document.pin,
      creator_id: document.creator_id,
      last_updated_by_id: document.latest_revision.creator_id,
      latest_revision: DocumentRevisionJSON.summary(document.latest_revision),
      inserted_at: document.inserted_at,
      updated_at: document.updated_at
    }

    case DocumentContentJSON.projection(document) do
      %{scope: :native} = scope ->
        Map.merge(shared, Map.put(scope, :category_id, document.category_id))

      scope ->
        shared
        |> Map.merge(scope)
        |> Map.merge(%{kind: document.kind, requirement_id: document.requirement_id})
    end
  end

  defp data(%Document{} = document) do
    document
    |> summary()
    |> Map.put(:latest_revision, DocumentRevisionJSON.data(document.latest_revision))
  end
end
