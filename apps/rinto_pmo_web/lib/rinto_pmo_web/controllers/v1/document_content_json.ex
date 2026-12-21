defmodule RintoPMOWeb.V1.DocumentContentJSON do
  @moduledoc false
  alias RintoPMO.Documents.{ContentBlocks, Scope}
  alias RintoPMOWeb.V1.{DocumentJSON, DocumentRevisionJSON}

  def description(%{document: document, revisions: revisions, working_copies: copies}) do
    document
    |> DocumentJSON.summary()
    |> Map.drop([:latest_revision])
    |> Map.merge(%{
      title: DocumentRevisionJSON.title(document.latest_revision),
      current_revision_id: document.latest_revision.id,
      revisions: Enum.map(revisions, &DocumentRevisionJSON.summary/1),
      working_copies: copies
    })
  end

  def content(%{document: document, current_revision_id: id} = result, labels?) do
    head = Map.merge(projection(document), %{document_id: document.id, current_revision_id: id})

    case result do
      %{revision: revision} ->
        Map.merge(head, %{
          revision_id: revision.id,
          parent_id: revision.parent_id,
          title: DocumentRevisionJSON.title(revision),
          creator_id: revision.creator_id,
          blocks: DocumentRevisionJSON.data(revision).blocks,
          markdown: source(revision, labels?)
        })

      %{working_copies: copies} ->
        Map.put(head, :working_copies, Enum.map(copies, &copy_content(&1, labels?)))
    end
  end

  def updated(%{outcome: :published, revision: revision} = result) do
    result
    |> Map.take([
      :outcome,
      :previous_revision_id,
      :current_revision_id,
      :inserted_block_ids,
      :creator_id
    ])
    |> Map.put(:revision, DocumentRevisionJSON.data(revision))
  end

  def updated(%{outcome: :unchanged, current_revision_id: id}),
    do: %{outcome: :unchanged, current_revision_id: id}

  def updated(%{outcome: :working_copy_saved, working_copy: copy} = result) do
    result
    |> Map.take([:outcome, :current_revision_id, :inserted_block_ids, :pending_resolutions])
    |> Map.put(:working_copy, copy_wire(copy))
  end

  def projection(document) do
    common = %{
      content_format: document.content_format,
      scope_binding_id: document.scope_binding_id,
      publish_mode: Scope.effective_mode(document)
    }

    case Scope.ownership(document) do
      :native ->
        Map.merge(common, %{
          scope: :native,
          locked: document.locked,
          category_id: document.category_id
        })

      :requirement ->
        Map.merge(common, %{
          scope: :requirement,
          requirement_id: document.requirement_id,
          status: document.status
        })

      _ ->
        Map.put(common, :status, document.status)
    end
  end

  defp source(%{blocks: [%{role: :title} | _] = blocks}, _labels?),
    do: elem(ContentBlocks.title_and_markdown(blocks), 1)

  defp source(revision, labels?),
    do: markdown(Enum.map(revision.blocks, &{&1.block_id, &1.content}), labels?)

  defp copy_wire(%{blocks: [%{role: :title} | _] = blocks} = copy) do
    {title, markdown} = ContentBlocks.title_and_markdown(blocks)
    blocks = Enum.map(blocks, &Map.take(&1, [:role, :block_id, :content, :actor_id]))
    Map.merge(copy, %{title: title, blocks: blocks, markdown: markdown})
  end

  defp copy_wire(copy), do: copy

  defp copy_content(%{blocks: [%{role: :title} | _]} = copy, _labels?), do: copy_wire(copy)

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
