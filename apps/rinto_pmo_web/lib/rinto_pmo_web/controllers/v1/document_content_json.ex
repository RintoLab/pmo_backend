defmodule RintoPMOWeb.V1.DocumentContentJSON do
  @moduledoc false
  alias RintoPMOWeb.V1.{DocumentJSON, DocumentRevisionJSON}

  def description(%{document: document, revisions: revisions, working_copies: copies}) do
    document
    |> DocumentJSON.summary()
    |> Map.drop([:latest_revision])
    |> Map.merge(%{
      title: document.latest_revision.title,
      current_revision_id: document.latest_revision.id,
      revisions: Enum.map(revisions, &DocumentRevisionJSON.summary/1),
      working_copies: copies
    })
  end

  def content(%{document: document, current_revision_id: id} = result, labels?) do
    head = %{document_id: document.id, status: document.status, current_revision_id: id}

    case result do
      %{revision: revision} ->
        Map.merge(head, %{
          revision_id: revision.id,
          parent_id: revision.parent_id,
          title: revision.title,
          blocks: DocumentRevisionJSON.data(revision).blocks,
          markdown: markdown(Enum.map(revision.blocks, &{&1.block_id, &1.content}), labels?)
        })

      %{working_copies: copies} ->
        Map.put(head, :working_copies, Enum.map(copies, &copy_content(&1, labels?)))
    end
  end

  def updated(%{outcome: :published, revision: revision}),
    do: %{outcome: :published, revision: DocumentRevisionJSON.data(revision)}

  def updated(%{outcome: :working_copy_saved, working_copy: copy}),
    do: %{outcome: :working_copy_saved, working_copy: copy}

  defp copy_content(copy, labels?) do
    blocks = Enum.map(copy["blocks"], &{&1["block_id"], &1["content"]})
    Map.put(copy, "markdown", markdown(blocks, labels?))
  end

  defp markdown(blocks, labels?) do
    Enum.map_join(blocks, "\n\n", fn
      {id, content} when labels? -> "[#{id}]\n#{content}"
      {_id, content} -> content
    end)
  end
end
