defmodule RintoPMO.Reviews.KeywordSearch do
  @moduledoc false

  import Ecto.Query

  alias RintoPMO.Documents.{DocumentBlock, Markdown}
  alias RintoPMO.Repo
  alias RintoPMO.Reviews.{DocumentRevision, Review, ReviewDocument}

  @source "draft_book_item"

  # The Web/REST authority admits the one installation owner. Only current
  # dedicated drafts under unarchived books are selected by this projection.
  def page(query, limit, previous) do
    initial = %{
      total: 0,
      prior: 0,
      prefix: digest(),
      delivered: digest(),
      items: [],
      count: 0,
      last: nil
    }

    folded_query = String.downcase(query)

    Repo.transact(fn repo ->
      rows()
      |> repo.stream(max_rows: 20)
      |> Enum.reduce_while(
        {:ok, initial},
        &scan_row(&1, &2, {query, folded_query, previous, limit})
      )
      |> case do
        {:ok, state} -> finalize(state, previous)
        error -> error
      end
    end)
  end

  defp scan_row(row, {:ok, state}, {query, folded, previous, limit}) do
    case match(row, query, folded) do
      {:ok, nil} -> {:cont, {:ok, state}}
      {:ok, item} -> {:cont, {:ok, accumulate(state, item, previous, limit)}}
      error -> {:halt, error}
    end
  end

  def still_current?(items) do
    versions = Map.new(items, &{&1.document_id, {&1.draft_book_id, &1.revision_id}})
    ids = Map.keys(versions)

    current =
      from(d in ReviewDocument,
        join: b in Review,
        on: b.id == d.review_id and is_nil(b.archived_at),
        join: r in DocumentRevision,
        on: r.document_id == d.id and r.version == d.version,
        where: d.id in ^ids and d.content_source == :dedicated,
        select: {d.id, {b.id, r.id}}
      )
      |> Repo.all()
      |> Map.new()

    versions == current
  end

  defp rows do
    from d in ReviewDocument,
      join: b in Review,
      on: b.id == d.review_id and is_nil(b.archived_at),
      left_join: r in DocumentRevision,
      on: r.document_id == d.id and r.version == d.version,
      left_join: t in DocumentBlock,
      on: t.revision_id == r.document_revision_id and t.role == :title and t.position == 0,
      where: d.content_source == :dedicated,
      order_by: [b.id, d.id],
      select: %{
        draft_book_id: b.id,
        document_id: d.id,
        revision_id: r.id,
        version: d.version,
        title: t.content,
        title_block_id: t.block_id,
        markdown:
          fragment(
            "(SELECT coalesce(string_agg(b.content, '' ORDER BY b.position), '') FROM document_blocks b WHERE b.revision_id = ? AND b.role = 'body')",
            r.document_revision_id
          )
      }
  end

  defp match(%{title: nil}, _, _), do: {:error, :content_integrity_error}

  defp match(row, query, folded) do
    case excerpt(row.title, folded) do
      nil ->
        body_match(row, folded)

      text ->
        item = result(row, text)
        {:ok, title_anchor(item, row, query)}
    end
  end

  defp body_match(row, folded) do
    case Markdown.visible_text(row.markdown) do
      {:ok, visible} ->
        case excerpt(visible, folded) do
          nil -> {:ok, nil}
          text -> {:ok, result(row, text)}
        end

      {:error, _} ->
        {:error, :content_integrity_error}
    end
  end

  defp title_anchor(item, row, query) do
    case :binary.match(row.title, query) do
      {start, size} ->
        Map.put(item, :anchor, %{block_id: row.title_block_id, start: start, end: start + size})

      :nomatch ->
        item
    end
  end

  defp result(row, excerpt),
    do:
      row
      |> Map.take([:draft_book_id, :document_id, :revision_id, :version, :title])
      |> Map.merge(%{source: @source, excerpt: excerpt})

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

  defp accumulate(state, item, previous, limit) do
    key = {item.draft_book_id, item.document_id}
    state = %{state | total: state.total + 1}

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

  defp finalize(state, previous) do
    seal = :crypto.hash_final(state.prefix)

    if previous &&
         (previous.total != state.total or previous.count != state.prior or previous.seal != seal) do
      {:error, :search_changed}
    else
      count = state.prior + state.count

      next =
        if state.last && state.total > count,
          do: %{
            last: state.last,
            count: count,
            total: state.total,
            seal: :crypto.hash_final(state.delivered)
          }

      response = %{
        applied_sources: [@source],
        source_counts: %{@source => state.total},
        total: state.total,
        items: Enum.reverse(state.items)
      }

      {:ok, {response, next}}
    end
  end

  defp digest, do: :crypto.hash_init(:sha256)

  defp seal_item(state, item) do
    data = :erlang.term_to_binary(item, [:deterministic])
    :crypto.hash_update(state, [<<byte_size(data)::size(64)>>, data])
  end
end
