defmodule RintoPMO.Reviews.Content do
  @moduledoc false

  import Ecto.Query
  require Logger

  alias RintoPMO.Documents.{ContentBlocks, Document}
  alias RintoPMO.Documents.DocumentRevision, as: PhysicalRevision
  alias RintoPMO.References.Web
  alias RintoPMO.Reviews.{DocumentRevision, ReviewDocument}

  def resolve(repo, %ReviewDocument{} = item, selector) do
    query = where(DocumentRevision, [r], r.document_id == ^item.id)

    raw =
      case selector do
        :current -> repo.get_by(query, version: item.version)
        {:revision, id} -> repo.get(query, id)
      end

    case raw do
      nil when selector == :current -> integrity(item.id)
      nil -> {:error, :not_found}
      revision -> project(repo, item, revision)
    end
  end

  def project(_repo, %{content_source: :legacy}, %{content_document_id: nil} = r),
    do: {:ok, %{r | content_source: :legacy}}

  def project(repo, %{content_source: :dedicated, document_id: id} = item, r)
      when is_binary(id) and r.content_document_id == id and is_binary(r.document_revision_id) do
    query =
      from p in PhysicalRevision,
        join: d in Document,
        on: d.id == p.document_id and not d.is_native and d.content_format == :blocks_v2,
        where: p.document_id == ^id and p.id == ^r.document_revision_id,
        preload: :blocks

    case repo.one(query) do
      %PhysicalRevision{blocks: [%{role: :title, position: 0} | body]} = physical ->
        if Enum.all?(body, &(&1.role == :body)) do
          {title, markdown} = ContentBlocks.title_and_markdown(physical.blocks)

          {:ok,
           %{
             r
             | content_source: :dedicated,
               title: title,
               markdown: markdown,
               creator_id: physical.creator_id,
               blocks: physical.blocks
           }}
        else
          integrity(item.id)
        end

      _ ->
        integrity(item.id)
    end
  end

  def project(_repo, item, _revision), do: integrity(item.id)

  def item_view(item, revision) do
    %{
      item
      | title: revision.title,
        markdown: revision.markdown,
        revision_id: revision.id,
        creator_id: revision.creator_id,
        blocks: revision.blocks
    }
  end

  def prepare(title, markdown) do
    case ContentBlocks.source(title, markdown) do
      {:ok, source} -> check_canonical(markdown, source)
      {:error, code, detail} -> {:error, {code, detail}}
    end
  end

  defp check_canonical(markdown, source) do
    case Web.normalize(markdown) do
      ^markdown -> {:ok, source}
      canonical -> {:error, {:content_preview_required, %{markdown: canonical}}}
    end
  end

  def blocks(source, nil, actor_id), do: ContentBlocks.initialize(source, actor_id)

  def blocks(source, [%{role: :title} = title | old], actor_id) do
    previous = Enum.group_by(old, & &1.content)
    counts = Enum.frequencies(source.body)

    # Preserve an exact match only when it is unambiguous on both sides. A
    # lone edited block is also unambiguous; use its ID for the first split.
    keep_first? = length(old) == 1 and Enum.all?(source.body, &(not Map.has_key?(previous, &1)))

    old_at = List.to_tuple(old)
    new_at = List.to_tuple(source.body)

    body =
      source.body
      |> Enum.with_index()
      |> Enum.map(fn {text, index} ->
        base =
          case {previous[text], counts[text], index, keep_first?} do
            {[block], 1, _, _} -> block
            {nil, 1, 0, true} -> hd(old)
            {nil, 1, _, _} -> adjacent_edit(old_at, new_at, previous, counts, index)
            _ -> nil
          end

        if base,
          do: entry(base, text, actor_id),
          else: %{role: :body, block_id: UUIDv7.generate(), actor_id: actor_id, content: text}
      end)

    [entry(title, source.title, actor_id) | body]
  end

  # A single changed slot between unchanged, unique neighbors has a stable
  # identity even when its text changes. Do not use this rule across a move
  # or when either text could also match another slot.
  defp adjacent_edit(old, new, previous, counts, i) when tuple_size(old) == tuple_size(new) do
    block = elem(old, i)

    if length(previous[block.content]) == 1 and not Map.has_key?(counts, block.content) and
         stable_neighbor?(old, new, previous, counts, i - 1) and
         stable_neighbor?(old, new, previous, counts, i + 1),
       do: block
  end

  defp adjacent_edit(_old, _new, _previous, _counts, _i), do: nil

  defp stable_neighbor?(old, _new, _previous, _counts, i) when i < 0 or i == tuple_size(old),
    do: true

  defp stable_neighbor?(old, new, previous, counts, i) do
    text = elem(new, i)
    elem(old, i).content == text and counts[text] == 1 and match?([_], previous[text])
  end

  defp entry(block, content, actor_id) do
    %{
      role: block.role,
      block_id: block.block_id,
      actor_id: if(block.content == content, do: block.actor_id, else: actor_id),
      content: content
    }
  end

  defp integrity(item) do
    Logger.warning("Draft book content mapping is inconsistent: document_id=#{item}")
    {:error, :content_integrity_error}
  end
end
