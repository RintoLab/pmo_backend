defmodule RintoPMO.Documents.NativeSearch do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Annotations.Annotation

  alias RintoPMO.Documents.{
    Chunk,
    ChunkIndex,
    ChunkIndexState,
    Document,
    DocumentBlock,
    Revisions
  }

  alias RintoPMO.{Repo, Search, Utils}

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
    profile = ChunkIndex.profile()
    allowed = collection(type, current, profile)

    with {:ok, hits} <- rank_visible(query, type, allowed, recall) do
      index_status = if type == "annotation", do: :ready, else: index_status(current, profile)

      {:ok,
       %{
         data: hits |> Enum.uniq_by(& &1.uri) |> Enum.take(opts[:limit] || 10),
         index_status: index_status
       }}
    end
  end

  defp heads(opts) do
    query =
      from d in Document,
        join: r in subquery(Revisions.latest()),
        on: r.document_id == d.id,
        join: title in DocumentBlock,
        on: title.revision_id == r.id and title.role == :title,
        where: d.is_native and d.content_format == :blocks_v2,
        select: %{
          id: d.id,
          revision_id: r.id,
          title: title.content,
          archived: not is_nil(d.archived_at)
        }

    query = if opts[:include_archived], do: query, else: where(query, [d], is_nil(d.archived_at))

    case opts[:requirement_id] do
      id when is_binary(id) -> where(query, [d], d.requirement_id == ^id)
      _ -> where(query, [d], is_nil(d.requirement_id))
    end
  end

  defp index_status(current, profile) do
    statuses =
      Repo.all(
        from d in subquery(current),
          left_join: i in ChunkIndexState,
          on: i.revision_id == d.revision_id and i.index_profile == ^profile,
          distinct: true,
          select: i.state
      )

    cond do
      statuses in [[], [:ready]] -> :ready
      Enum.any?(statuses, &(&1 in [:ready, :failed])) -> :incomplete
      true -> :building
    end
  end

  defp collection("annotation", heads, _profile) do
    from a in Annotation,
      as: :hit,
      join: doc in subquery(heads),
      on: a.document_id == doc.id and a.revision_id == doc.revision_id,
      where: not is_nil(a.embedding),
      select: %{
        id: a.id,
        document_id: doc.id,
        revision_id: doc.revision_id,
        title: doc.title,
        archived: doc.archived,
        block_id: a.block_id,
        text: a.content,
        selection: a.selection
      }
  end

  defp collection(_type, heads, profile) do
    from c in Chunk,
      as: :hit,
      join: doc in subquery(heads),
      on: doc.id == c.document_id and doc.revision_id == c.revision_id,
      join: state in ChunkIndexState,
      on: state.revision_id == c.revision_id and state.index_profile == c.index_profile,
      join: b in DocumentBlock,
      as: :block,
      on: b.id == c.document_block_id and b.revision_id == c.revision_id,
      where: c.index_profile == ^profile and state.state == :ready and not is_nil(c.embedding),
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

  defp rank_visible(query, type, allowed, count) do
    if Repo.exists?(allowed) do
      with {:ok, vector} <- Utils.module(:ai).embed_query(query),
           candidates = recall_ids(allowed, type, Pgvector.new(vector), count),
           visible = resolve(allowed, candidates, type),
           {:ok, ranked} <- Search.score_candidates(query, visible) do
        current = MapSet.new(resolve(allowed, ids(ranked), type), & &1.id)
        {:ok, for(hit <- ranked, MapSet.member?(current, hit.id), do: present(hit, type))}
      else
        _ -> {:error, :search_unavailable, %{}}
      end
    else
      {:ok, []}
    end
  end

  defp recall_ids(query, "annotation", vector, count), do: neighbors(query, vector, count)

  defp recall_ids(query, _type, vector, count) do
    Enum.flat_map([:title, :body], fn role ->
      query |> where([block: b], b.role == ^role) |> neighbors(vector, count)
    end)
  end

  defp neighbors(query, vector, count) do
    query
    |> exclude(:select)
    |> order_by([hit: h], asc: fragment("? <=> ?", h.embedding, ^vector), asc: h.id)
    |> limit(^count)
    |> select([hit: h], h.id)
    |> Repo.all()
  end

  defp ids(rows), do: Enum.map(rows, & &1.id)
  defp resolve(_query, [], _type), do: []

  defp resolve(query, ids, type) do
    by_id = Repo.all(where(query, [hit: h], h.id in ^ids)) |> Map.new(&{&1.id, &1})

    Enum.flat_map(ids, fn id ->
      case excerpt(by_id[id], type) do
        nil -> []
        hit -> [hit]
      end
    end)
  end

  defp excerpt(nil, _type), do: nil

  defp excerpt(%{selection: %{"start" => first, "end" => last}, block_id: id} = hit, "annotation")
       when not is_nil(id),
       do: Map.merge(hit, %{start_byte: first, end_byte: last})

  defp excerpt(hit, "annotation"), do: hit

  defp excerpt(%{text: text, start_byte: start, end_byte: stop} = hit, _type) do
    if start >= 0 and start < stop and stop <= byte_size(text) do
      fragment = binary_part(text, start, stop - start)
      if String.valid?(fragment), do: %{hit | text: fragment}
    end
  end

  defp present(hit, type) do
    key =
      case type do
        "document" -> hit.document_id
        "block" -> hit.block_id
        "annotation" -> hit.id
      end

    hit
    |> Map.take([
      :document_id,
      :revision_id,
      :block_id,
      :start_byte,
      :end_byte,
      :title,
      :archived,
      :score
    ])
    |> Map.merge(%{
      type: type,
      uri: "rinto://#{type}/#{key}",
      excerpt: String.slice(hit.text, 0, 320),
      document_title: hit.title
    })
  end
end
