defmodule RintoPMO.Knowledge.SemanticRead do
  @moduledoc false

  use RintoPMO, :context
  alias RintoPMO.Utils

  @dimensions 1024
  # Qwen3-Embedding-0.6B and Qwen3-Reranker-0.6B, served as "qwen3".
  # Recalibrate before changing either model or its response score scale.
  @cosine_distance_ceiling 0.70
  @rerank_floor 0.50
  @batch_size 50
  @ranking_fields [:id, :version, :text, :confirmed_at]

  def markdown(candidates, query, kind) do
    with {:ok, rows} <- match_all(candidates, query, kind, [:text]) do
      rows |> Enum.map(& &1.text) |> assemble()
    end
  end

  def match_all(candidates, nil, _kind, fields) do
    rows = candidates |> projection(fields) |> order_by([c], [c.confirmed_at, c.id]) |> Repo.all()
    {:ok, Enum.map(rows, &Map.take(&1, fields))}
  end

  def match_all(candidates, query, kind, fields) do
    with {:ok, rows} <- rank_all(candidates, query, kind, :all, fields) do
      {:ok, Enum.map(rows, &Map.take(&1, fields))}
    end
  end

  def rank(candidates, query, kind, mode),
    do: rank_all(candidates, query, kind, mode, [])

  defp rank_all(candidates, query, kind, mode, fields) do
    if Repo.exists?(candidates) do
      with :ok <- check_profile(mode),
           :ok <- ready(candidates, kind),
           {:ok, raw} <- Utils.module(:ai).embed_query(query),
           {:ok, vector} <- vector(raw) do
        rank_snapshot(candidates, query, vector, kind, mode, fields)
      else
        {:error, reason} = error when reason in [:fact_index_updating, :habit_index_updating] ->
          error

        {:error, :ai_unavailable, _details} = error ->
          error

        _ ->
          unavailable(:query_embedding)
      end
    else
      {:ok, []}
    end
  end

  defp rank_snapshot(candidates, query, vector, kind, mode, fields) do
    with {:ok, snapshot} <- snapshot(candidates, vector, kind, fields),
         {:ok, ranked} <- rerank(query, recall(snapshot, mode)),
         {:ok, latest} <- snapshot(candidates, vector, kind, fields),
         true <- snapshot == latest do
      {:ok, results(ranked, mode)}
    else
      false -> updating(kind)
      error -> error
    end
  end

  defp check_profile({:limit, _limit}), do: :ok

  defp check_profile(:all) do
    ai = Application.fetch_env!(:rinto_pmo, :ai)

    if ai[:embedding_model] == "qwen3" and ai[:rerank_model] == "qwen3",
      do: :ok,
      else: unavailable(:knowledge_relevance_profile)
  end

  defp snapshot(candidates, vector, kind, fields) do
    rows =
      candidates
      |> projection(fields)
      |> order_by([c], c.id)
      |> select_merge([c], %{distance: fragment("? <=> ?", c.embedding, ^vector)})
      |> Repo.all()

    if Enum.any?(rows, &is_nil(&1.distance)), do: updating(kind), else: {:ok, rows}
  end

  defp projection(candidates, fields) do
    # Explicit field selections preserve Ecto's UUIDv7 loader on subqueries.
    query =
      from c in subquery(candidates),
        select: %{id: c.id, version: c.version, text: c.text, confirmed_at: c.confirmed_at}

    case fields -- @ranking_fields do
      [] -> query
      extra -> select_merge(query, [c], map(c, ^extra))
    end
  end

  defp ready(candidates, kind) do
    if Repo.exists?(from c in subquery(candidates), where: is_nil(c.embedding)),
      do: updating(kind),
      else: :ok
  end

  defp recall(snapshot, :all),
    do: Enum.filter(snapshot, &(&1.distance <= @cosine_distance_ceiling))

  defp recall(snapshot, {:limit, _limit}),
    do: Enum.sort_by(snapshot, &{&1.distance, &1.id}) |> Enum.take(@batch_size)

  defp rerank(query, rows) do
    rows
    |> Enum.chunk_every(@batch_size)
    |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
      case rerank_batch(query, batch) do
        {:ok, scored} -> {:cont, {:ok, scored ++ acc}}
        error -> {:halt, error}
      end
    end)
  end

  defp rerank_batch(query, batch) do
    with {:ok, scores} <- Utils.module(:ai).rerank(query, Enum.map(batch, & &1.text)),
         true <- complete?(scores, length(batch)) do
      rows = List.to_tuple(batch)
      {:ok, Enum.map(scores, &Map.put(elem(rows, &1.index), :score, &1.score))}
    else
      _ -> unavailable(:rerank)
    end
  end

  defp complete?(scores, count) when is_list(scores) do
    indices = for %{index: i, score: s} <- scores, is_number(s), do: i
    length(scores) == count and Enum.sort(indices) === Enum.to_list(0..(count - 1))
  end

  defp complete?(_scores, _count), do: false

  defp results(rows, :all),
    do: rows |> Enum.filter(&(&1.score >= @rerank_floor)) |> ordered()

  defp results(rows, {:limit, limit}), do: rows |> ordered() |> Enum.take(limit)

  defp ordered(rows), do: Enum.sort_by(rows, &{-&1.score, &1.id})

  def vector(list) when is_list(list) and length(list) == @dimensions do
    if Enum.all?(list, &is_number/1) and Enum.any?(list, &(&1 != 0)),
      do: {:ok, Pgvector.new(list)},
      else: {:error, :invalid_embedding}
  end

  def vector(_list), do: {:error, :invalid_embedding}

  defp assemble(texts) do
    markdown = Enum.join(texts, "\n\n")
    {:ok, %{markdown: markdown, count: length(texts), byte_length: byte_size(markdown)}}
  end

  defp updating(:habit), do: {:error, :habit_index_updating}
  defp updating(:fact), do: {:error, :fact_index_updating}
  defp unavailable(stage), do: {:error, :ai_unavailable, %{stage: stage}}
end
