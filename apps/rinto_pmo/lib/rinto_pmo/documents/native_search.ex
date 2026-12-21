defmodule RintoPMO.Documents.NativeSearch do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Annotations.{Annotation, AnnotationReply}

  alias RintoPMO.Documents.{
    Chunk,
    ChunkIndex,
    ChunkIndexState,
    Document,
    DocumentBlock,
    DocumentRevision,
    Revisions
  }

  alias RintoPMO.{Embeddings, Repo, Search, Text, Utils}

  @types ~w(document block annotation)
  @max_recall 100

  def search(query, opts) do
    type = opts[:type]
    recall = opts[:recall_limit] || 40

    cond do
      String.trim(query) == "" ->
        {:error, :blank_query, %{}}

      type not in @types ->
        {:error, :unsearchable_type, %{type: type}}

      recall > @max_recall ->
        {:error, :recall_limit_too_large, %{max: @max_recall, given: recall}}

      true ->
        run(query, type, recall, opts)
    end
  end

  defp run(query, type, recall, opts) do
    current = heads(opts)
    {collections, states} = collections(type, current, opts)

    with {:ok, hits} <- rank_visible(query, collections, recall) do
      status = index_status(states)

      rows = hits |> Enum.map(&present(&1, type)) |> Enum.uniq_by(& &1.uri)
      {:ok, %{data: Enum.take(rows, opts[:limit] || 10), index_status: status}}
    end
  end

  defp heads(opts) do
    query =
      from d in Document,
        join: r in subquery(Revisions.latest()),
        on: r.document_id == d.id,
        left_join: t in DocumentBlock,
        on: t.revision_id == r.id and t.role == :title,
        where: d.is_native,
        select: %{
          id: d.id,
          revision_id: r.id,
          title: coalesce(t.content, r.title),
          archived: not is_nil(d.archived_at),
          content_format: d.content_format
        }

    query = if opts[:include_archived], do: query, else: where(query, [d], is_nil(d.archived_at))
    query = if kind = opts[:kind], do: where(query, [d], d.kind == ^kind), else: query

    case opts[:requirement_id] do
      id when is_binary(id) -> where(query, [d], d.requirement_id == ^id)
      _ -> where(query, [d], is_nil(d.requirement_id) and d.content_format == :blocks_v2)
    end
  end

  defp chunk_states(current, profile) do
    Repo.all(
      from d in subquery(current),
        left_join: i in ChunkIndexState,
        on: i.revision_id == d.revision_id and i.index_profile == ^profile,
        where: d.content_format == :blocks_v2,
        distinct: true,
        select: i.state
    )
  end

  defp index_status(states) do
    cond do
      Enum.all?(states, &(&1 == :ready)) -> :ready
      Enum.any?(states, &(&1 in [:ready, :failed])) -> :incomplete
      true -> :building
    end
  end

  defp collections("annotation", heads, _opts), do: profiled([notes(heads), replies(heads)])

  defp collections(_type, heads, opts) do
    profile = ChunkIndex.profile()
    chunks = chunk_collection(heads, profile)
    groups = Enum.map([:title, :body], fn role -> where(chunks, [block: b], b.role == ^role) end)
    states = chunk_states(heads, profile)

    if opts[:requirement_id] do
      {legacy, legacy_states} = profiled([legacy_blocks(heads)])
      {groups ++ legacy, states ++ legacy_states}
    else
      {groups, states}
    end
  end

  # Completeness, recall and post-rerank hydration all start from the same
  # scoped, nonblank sources. A historical vector without a known identity is
  # outstanding work, never a candidate for the current query model.
  defp profiled(groups) do
    profile = Embeddings.document_profile()

    ready =
      Enum.map(groups, fn query ->
        where(query, [hit: h], not is_nil(h.embedding) and h.embedding_profile == ^profile)
      end)

    missing? =
      Enum.any?(groups, fn query ->
        Repo.exists?(
          where(
            query,
            [hit: h],
            is_nil(h.embedding) or is_nil(h.embedding_profile) or h.embedding_profile != ^profile
          )
        )
      end)

    states = if Enum.any?(ready, &Repo.exists?/1), do: [:ready], else: []
    {ready, if(missing?, do: [:building | states], else: states)}
  end

  defp notes(heads) do
    from(a in Annotation, as: :hit)
    |> project_note(heads, :hit)
  end

  defp replies(heads) do
    from(reply in AnnotationReply,
      as: :hit,
      join: a in Annotation,
      as: :note,
      on: a.id == reply.annotation_id
    )
    |> project_note(heads, :note)
  end

  defp project_note(query, heads, note) do
    from [hit: h] in query,
      join: doc in subquery(heads),
      on: field(as(^note), :document_id) == doc.id,
      join: r in DocumentRevision,
      on:
        r.document_id == doc.id and
          r.id == coalesce(field(as(^note), :revision_id), doc.revision_id),
      left_join: t in DocumentBlock,
      on: t.revision_id == r.id and t.role == :title,
      where: fragment("btrim(?) <> ''", h.content),
      select: %{
        id: h.id,
        key: field(as(^note), :id),
        document_id: doc.id,
        revision_id: r.id,
        title: coalesce(t.content, r.title),
        archived: doc.archived,
        block_id: field(as(^note), :block_id),
        text: h.content,
        selection: field(as(^note), :selection)
      }
  end

  defp chunk_collection(heads, profile) do
    from c in Chunk,
      as: :hit,
      join: doc in subquery(heads),
      on: doc.id == c.document_id and doc.revision_id == c.revision_id,
      join: state in ChunkIndexState,
      on: state.revision_id == c.revision_id and state.index_profile == c.index_profile,
      join: b in DocumentBlock,
      as: :block,
      on: b.id == c.document_block_id and b.revision_id == c.revision_id,
      where:
        doc.content_format == :blocks_v2 and c.index_profile == ^profile and
          state.state == :ready and not is_nil(c.embedding),
      select: %{
        id: c.id,
        document_id: doc.id,
        revision_id: doc.revision_id,
        title: doc.title,
        archived: doc.archived,
        block_id: b.block_id,
        start_byte: c.start_byte,
        end_byte: c.end_byte,
        text: b.content
      }
  end

  # Legacy requirement vectors keep their original recall bucket. Cosine
  # ordering never mixes legacy and Chunk vectors; only the reranker compares
  # the source passages gathered independently from the permitted current heads.
  defp legacy_blocks(heads) do
    from b in DocumentBlock,
      as: :hit,
      join: doc in subquery(heads),
      on: doc.revision_id == b.revision_id,
      where: doc.content_format == :legacy and fragment("btrim(?) <> ''", b.content),
      select: %{
        id: b.id,
        document_id: doc.id,
        revision_id: doc.revision_id,
        title: doc.title,
        archived: doc.archived,
        block_id: b.block_id,
        start_byte: 0,
        end_byte: fragment("octet_length(?)", b.content),
        text: b.content
      }
  end

  defp rank_visible(query, collections, count) do
    if Enum.any?(collections, &Repo.exists?/1) do
      with {:ok, vector} <- Utils.module(:ai).embed_query(query),
           candidates = recall(collections, Pgvector.new(vector), count),
           {:ok, ranked} <- Search.score_candidates(query, candidates) do
        {:ok, still_visible(collections, ranked)}
      else
        _ -> {:error, :search_unavailable, %{}}
      end
    else
      {:ok, []}
    end
  end

  defp recall(collections, vector, count) do
    collections
    |> Enum.with_index()
    |> Enum.flat_map(fn {query, bucket} ->
      query |> resolve(neighbors(query, vector, count)) |> Enum.map(&Map.put(&1, :bucket, bucket))
    end)
  end

  defp still_visible(collections, ranked) do
    gated =
      ranked
      |> Enum.group_by(& &1.bucket)
      |> Enum.flat_map(fn {bucket, hits} ->
        query = Enum.at(collections, bucket)
        for hit <- resolve(query, Enum.map(hits, & &1.id)), do: {{bucket, hit.id}, hit}
      end)
      |> Map.new()

    for hit <- ranked,
        seen = gated[{hit.bucket, hit.id}],
        seen.revision_id == hit.revision_id and seen.text == hit.text and
          seen[:start_byte] == hit[:start_byte] and seen[:end_byte] == hit[:end_byte],
        do: Map.put(seen, :score, hit.score)
  end

  defp neighbors(query, vector, count) do
    query
    |> exclude(:select)
    |> order_by([h], asc: fragment("? <=> ?", h.embedding, ^vector), asc: h.id)
    |> limit(^count)
    |> select([h], h.id)
    |> Repo.all()
  end

  defp resolve(_query, []), do: []

  defp resolve(query, ids) do
    by_id = Repo.all(where(query, [h], h.id in ^ids)) |> Map.new(&{&1.id, &1})
    for id <- ids, hit = excerpt(by_id[id]), do: hit
  end

  defp excerpt(nil), do: nil

  defp excerpt(%{selection: %{"start" => first, "end" => last}, block_id: id} = hit)
       when not is_nil(id), do: Map.merge(hit, %{start_byte: first, end_byte: last})

  defp excerpt(%{key: _} = hit), do: hit

  defp excerpt(%{text: text, start_byte: start, end_byte: stop} = hit) do
    if start >= 0 and start < stop and stop <= byte_size(text) do
      fragment = binary_part(text, start, stop - start)
      if String.valid?(fragment), do: %{hit | text: fragment}
    end
  end

  defp present(hit, type) do
    {key, title} =
      case type do
        "document" -> {hit.document_id, hit.title}
        "block" -> {hit.block_id, Text.heading(hit.text)}
        "annotation" -> {hit.key, hit.title}
      end

    hit
    |> Map.take([
      :document_id,
      :revision_id,
      :block_id,
      :start_byte,
      :end_byte,
      :archived,
      :score
    ])
    |> Map.merge(%{
      type: type,
      uri: "rinto://#{type}/#{key}",
      title: title,
      excerpt: String.slice(hit.text, 0, 320),
      document_title: hit.title
    })
  end
end
