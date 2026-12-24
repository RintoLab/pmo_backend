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
        document_revision_id: revision.document_revision_id,
        creator_id: revision.creator_id,
        blocks: revision.blocks
    }
  end

  def prepare(title, markdown) do
    canonical = normalize_markdown(markdown)

    case ContentBlocks.source(title, canonical) do
      {:ok, source} -> {:ok, source}
      {:error, code, detail} -> {:error, {code, detail}}
    end
  end

  defp normalize_markdown(markdown) when is_binary(markdown) do
    if String.valid?(markdown) and :binary.match(markdown, <<0>>) == :nomatch,
      do: Web.normalize(markdown),
      else: markdown
  end

  defp normalize_markdown(markdown), do: markdown

  def blocks(source, nil, actor_id), do: ContentBlocks.initialize(source, actor_id)

  def blocks(source, [%{role: :title} = title | old], actor_id) do
    previous = old |> Enum.with_index() |> Enum.group_by(fn {block, _} -> block.content end)
    counts = Enum.frequencies(source.body)

    exact =
      source.body
      |> Enum.with_index()
      |> Enum.flat_map(fn {text, next} ->
        case {previous[text], counts[text]} do
          {[{_block, before}], 1} -> [{before, next}]
          _ -> []
        end
      end)

    old_at = List.to_tuple(old)
    new_at = List.to_tuple(source.body)
    claimed = claimed_prefix(old, exact)

    aligned =
      [{-1, -1} | exact] ++ [{tuple_size(old_at), tuple_size(new_at)}]

    gaps = Enum.chunk_every(aligned, 2, 1, :discard)
    context = {old_at, new_at, claimed, previous, counts}

    mapping =
      Enum.reduce(gaps, Map.new(exact, fn {i, j} -> {j, i} end), &align_gap(&1, &2, context))

    body =
      source.body
      |> Enum.with_index()
      |> Enum.map(fn {text, index} ->
        case Map.fetch(mapping, index) do
          {:ok, before} -> entry(elem(old_at, before), text, actor_id)
          :error -> %{role: :body, block_id: UUIDv7.generate(), actor_id: actor_id, content: text}
        end
      end)

    [entry(title, source.title, actor_id) | body]
  end

  defp claimed_prefix(old, exact) do
    claimed = MapSet.new(exact, &elem(&1, 0))

    sums =
      old
      |> Enum.with_index()
      |> Enum.scan(0, fn {_block, i}, count ->
        count + if(MapSet.member?(claimed, i), do: 1, else: 0)
      end)

    List.to_tuple([0 | sums])
  end

  # Between unchanged neighbors, a single edited block can keep its identity.
  # For a split/merge, carry the first identity only when the first source
  # piece is demonstrably a prefix. Never reuse a block claimed by a move.
  defp align_gap([{left_old, left_new}, {right_old, right_new}], mapping, context) do
    {old, new, claimed, previous, counts} = context
    i = left_old + 1
    j = left_new + 1
    lengths = {right_old - i, right_new - j}

    if i < right_old and j < right_new and elem(claimed, i) == elem(claimed, right_old) do
      before = elem(old, i).content
      after_text = elem(new, j)

      if match?([_], previous[before]) and counts[after_text] == 1 and
           aligned_first?(lengths, before, after_text),
         do: Map.put(mapping, j, i),
         else: mapping
    else
      mapping
    end
  end

  defp aligned_first?({1, 1}, _, _), do: true
  defp aligned_first?({1, _}, before, after_text), do: String.starts_with?(before, after_text)
  defp aligned_first?({_, 1}, before, after_text), do: String.starts_with?(after_text, before)
  defp aligned_first?(_, _, _), do: false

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
