defmodule RintoPMO.BusinessKeywordSearch do
  @moduledoc false

  import Ecto.Query

  alias RintoPMO.Documents.{Document, DocumentBlock, DocumentRevision, Markdown}
  alias RintoPMO.Knowledge.{Fact, FactRevision}
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Reviews.DocumentRevision, as: BookRevision
  alias RintoPMO.Reviews.{Review, ReviewDocument}

  @book "draft_book_item"
  @requirement "requirement_body"
  @fact "fact"
  @habit "habit"
  @sources [@book, @requirement, @fact, @habit]

  def sources, do: @sources

  # REST's installation-owner authority is verified at the entry and after
  # scanning. Each branch filters its authorized business scope and picks at
  # most one current version per business identity before the union streams.
  # The single SQL statement gives the selected branches the same read snapshot.
  def page(query, sources, limit, previous) do
    state = %{
      counts: Map.new(sources, &{&1, 0}),
      prior: 0,
      prefix: digest(),
      delivered: digest(),
      candidates: digest(),
      items: [],
      count: 0,
      last: nil
    }

    needle = {query, String.downcase(query)}

    Repo.transact(fn repo ->
      sources
      |> rows()
      |> repo.stream(max_rows: 20)
      |> Enum.reduce_while({:ok, state}, &scan(&1, &2, needle, previous, limit))
      |> case do
        {:ok, final} -> finish(final, sources, previous)
        error -> error
      end
    end)
  end

  # Re-read the complete eligible version set on a fresh SQL snapshot. When
  # immutable version identities are unchanged, the authorized counts, prefix
  # and returned page are unchanged without parsing all Markdown a second time.
  def same_candidates?(sources, expected) do
    query =
      from row in rows(sources),
        select: {row.rank, row.parent_id, row.id, row.revision_id, row.title_block_id}

    Repo.transact(fn repo ->
      seal =
        query
        |> repo.stream(max_rows: 80)
        |> Enum.reduce(digest(), &seal_item(&2, &1))
        |> :crypto.hash_final()

      {:ok, seal == expected}
    end) == {:ok, true}
  end

  defp rows([first | rest]) do
    combined = Enum.reduce(rest, source_rows(first), &union_rows/2)
    from row in subquery(combined), order_by: [row.rank, row.parent_id, row.id]
  end

  defp union_rows(source, combined), do: union_all(combined, ^source_rows(source))

  defp source_rows(@book), do: draft_rows()
  defp source_rows(@requirement), do: requirement_rows()
  defp source_rows(@fact), do: knowledge_rows(:fact, 2)
  defp source_rows(@habit), do: knowledge_rows(:habit, 3)

  defp draft_rows do
    from item in ReviewDocument,
      join: b in Review,
      on: b.id == item.review_id and is_nil(b.archived_at),
      left_join: r in BookRevision,
      on: r.document_id == item.id and r.version == item.version,
      left_join: d in Document,
      on: d.id == item.document_id and not d.is_native and d.content_format == :blocks_v2,
      left_join: v in DocumentRevision,
      on: v.id == r.document_revision_id and v.document_id == d.id,
      left_join: t in DocumentBlock,
      on: t.revision_id == v.id and t.role == :title and t.position == 0,
      where: item.content_source == :dedicated,
      select: %{
        rank: fragment("0"),
        parent_id: b.id,
        id: item.id,
        revision_id: r.id,
        version: item.version,
        title: t.content,
        title_block_id: t.block_id,
        applies_to: type(^nil, :string),
        evidence: type(^nil, :string),
        markdown:
          fragment(
            "(SELECT coalesce(string_agg(b.content, '' ORDER BY b.position), '') FROM document_blocks b WHERE b.revision_id = ? AND b.role = 'body')",
            v.id
          )
      }
  end

  defp requirement_rows do
    from item in Requirement,
      left_join: d in Document,
      on:
        d.id == item.document_id and not d.is_native and d.content_format == :blocks_v2 and
          is_nil(d.requirement_id),
      left_join: v in DocumentRevision,
      on: v.document_id == d.id and v.is_latest,
      left_join: t in DocumentBlock,
      on: t.revision_id == v.id and t.role == :title and t.position == 0,
      where: item.content_source == :dedicated and is_nil(item.archived_at),
      select: %{
        rank: fragment("1"),
        parent_id: type(^nil, UUIDv7),
        id: item.id,
        revision_id: v.id,
        version: type(^nil, :integer),
        title: t.content,
        title_block_id: t.block_id,
        applies_to: type(^nil, :string),
        evidence: type(^nil, :string),
        markdown:
          fragment(
            "(SELECT coalesce(string_agg(b.content, '' ORDER BY b.position), '') FROM document_blocks b WHERE b.revision_id = ? AND b.role = 'body')",
            v.id
          )
      }
  end

  # Use the approved business revision, never a pending pointer, the physical
  # document head, or the most recently submitted Habit sequence.
  defp knowledge_rows(type, rank) do
    from f in Fact.of_type(type),
      join: r in FactRevision,
      on: r.fact_id == f.id and r.id == f.current_revision_id and r.status == :confirmed,
      left_join: d in Document,
      on:
        d.id == f.document_id and d.id == r.content_document_id and not d.is_native and
          d.content_format == :blocks_v2,
      left_join: v in DocumentRevision,
      on: v.document_id == d.id and v.id == r.document_revision_id,
      left_join: t in DocumentBlock,
      on: t.revision_id == v.id and t.role == :title and t.position == 0,
      where: is_nil(f.archived_at),
      select: %{
        rank: type(^rank, :integer),
        parent_id: type(^nil, UUIDv7),
        id: f.id,
        revision_id: r.id,
        version: r.habit_content_seq,
        title:
          fragment(
            "CASE WHEN ? = 'legacy' THEN ? ELSE ? END",
            f.content_source,
            r.subject,
            t.content
          ),
        title_block_id: t.block_id,
        applies_to: r.applies_to,
        evidence: r.evidence,
        markdown:
          fragment(
            "CASE WHEN ? = 'legacy' THEN ? ELSE (SELECT coalesce(string_agg(b.content, '' ORDER BY b.position), '') FROM document_blocks b WHERE b.revision_id = ? AND b.role = 'body') END",
            f.content_source,
            r.statement,
            v.id
          )
      }
  end

  defp scan(row, {:ok, state}, needle, previous, limit) do
    key = {row.rank, row.parent_id, row.id, row.revision_id, row.title_block_id}
    state = %{state | candidates: seal_item(state.candidates, key)}

    case match(row, needle) do
      {:ok, nil} -> {:cont, {:ok, state}}
      {:ok, item} -> {:cont, {:ok, accumulate(state, row, item, previous, limit)}}
      error -> {:halt, error}
    end
  end

  defp match(%{title: nil}, _), do: {:error, :content_integrity_error}

  defp match(row, {query, folded}) do
    case excerpt(row.title, folded) do
      nil -> body_match(row, folded)
      text -> {:ok, anchor(result(row, text), row, query)}
    end
  end

  defp body_match(row, folded) do
    fields = [row.markdown, row.applies_to, row.evidence]

    case Enum.reduce_while(fields, {:ok, nil}, &first_excerpt(&1, &2, folded)) do
      {:ok, nil} -> {:ok, nil}
      {:ok, text} -> {:ok, result(row, text)}
      error -> error
    end
  end

  defp first_excerpt(nil, acc, _needle), do: {:cont, acc}

  defp first_excerpt(markdown, acc, needle) do
    case Markdown.visible_text(markdown) do
      {:ok, visible} ->
        case excerpt(visible, needle) do
          nil -> {:cont, acc}
          text -> {:halt, {:ok, text}}
        end

      {:error, _} ->
        {:halt, {:error, :content_integrity_error}}
    end
  end

  defp anchor(item, %{title_block_id: nil}, _query), do: item

  defp anchor(item, row, query) do
    case :binary.match(row.title, query) do
      {start, size} ->
        Map.put(item, :anchor, %{block_id: row.title_block_id, start: start, end: start + size})

      :nomatch ->
        item
    end
  end

  defp result(%{rank: 0} = row, excerpt),
    do: %{
      source: @book,
      draft_book_id: row.parent_id,
      document_id: row.id,
      revision_id: row.revision_id,
      version: row.version,
      title: row.title,
      excerpt: excerpt
    }

  defp result(%{rank: 1} = row, excerpt),
    do: %{
      source: @requirement,
      id: row.id,
      body_revision_id: row.revision_id,
      title: row.title,
      excerpt: excerpt
    }

  defp result(%{rank: 2} = row, excerpt), do: knowledge_hit(@fact, row, excerpt)

  defp result(%{rank: 3} = row, excerpt) do
    @habit |> knowledge_hit(row, excerpt) |> Map.put(:content_seq, row.version)
  end

  defp knowledge_hit(source, row, excerpt) do
    %{
      source: source,
      id: row.id,
      revision_id: row.revision_id,
      title: row.title,
      excerpt: excerpt
    }
  end

  defp excerpt(text, folded_query) do
    folded = String.downcase(text)

    case :binary.match(folded, folded_query) do
      :nomatch ->
        nil

      {bytes, _} ->
        prefix_length = folded |> binary_part(0, bytes) |> String.length()
        text |> String.slice(max(prefix_length - 36, 0), 160) |> String.trim()
    end
  end

  defp accumulate(state, row, item, previous, limit) do
    key = {row.rank, row.parent_id || "", row.id}
    state = update_in(state.counts[item.source], &(&1 + 1))

    cond do
      previous && key <= previous.last ->
        %{
          state
          | prior: state.prior + 1,
            prefix: seal_item(state.prefix, item),
            delivered: seal_item(state.delivered, item)
        }

      state.count < limit ->
        %{
          state
          | items: [item | state.items],
            count: state.count + 1,
            last: key,
            delivered: seal_item(state.delivered, item)
        }

      true ->
        state
    end
  end

  defp finish(state, sources, previous) do
    prefix = :crypto.hash_final(state.prefix)

    if previous &&
         (previous.counts != state.counts or previous.count != state.prior or
            previous.seal != prefix) do
      {:error, :search_changed}
    else
      count = state.prior + state.count
      total = state.counts |> Map.values() |> Enum.sum()

      next =
        if state.last && total > count,
          do: %{
            last: state.last,
            count: count,
            counts: state.counts,
            seal: :crypto.hash_final(state.delivered)
          }

      {:ok,
       {%{
          applied_sources: sources,
          source_counts: state.counts,
          total: total,
          items: Enum.reverse(state.items)
        }, next, :crypto.hash_final(state.candidates)}}
    end
  end

  defp digest, do: :crypto.hash_init(:sha256)

  defp seal_item(state, item) do
    data = :erlang.term_to_binary(item, [:deterministic])
    :crypto.hash_update(state, [<<byte_size(data)::size(64)>>, data])
  end
end
