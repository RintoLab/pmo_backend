defmodule RintoPMO.Knowledge.FactIndex do
  @moduledoc false
  use RintoPMO, :context

  alias RintoPMO.Documents.{
    Chunk,
    ChunkIndex,
    ChunkIndexState,
    Document,
    DocumentBlock,
    DocumentRevision
  }

  alias RintoPMO.Knowledge.{Fact, FactLabel, FactRevision, Labels, SemanticRead}
  alias RintoPMO.Utils

  @dimensions 1024
  @recall_limit 50

  def fill(_type \\ :fact), do: :empty

  def fill_revision(_id), do: :ok

  def search(label_id, query, limit) do
    visible = visible_library(label_id)

    if Repo.exists?(visible) do
      with :ok <- dedicated_index_ready(visible),
           {:ok, vector} <- query_vector(query) do
        rank_current(visible, query, vector, limit, 1, &allow_read/0)
      end
    else
      {:ok, []}
    end
  end

  # Unlike the retired search interface, v2 reads never create fact vectors.
  def search_visible(visible, query, limit, authorize \\ &allow_read/0) do
    if Repo.exists?(visible) do
      with :ok <- dedicated_index_ready(visible),
           {:ok, vector} <- query_vector(query) do
        rank_current(visible, query, vector, limit, 1, authorize)
      end
    else
      {:ok, []}
    end
  end

  defp allow_read, do: :ok

  defp dedicated_index_ready(visible) do
    profile = ChunkIndex.profile()

    visible
    |> eligible_dedicated(profile)
    |> check_dedicated_readiness()
  end

  def temporary_skill(label_id, query),
    do: effective(label_id) |> SemanticRead.markdown(query, :fact)

  def list_effective(label_id, query) do
    fields = [:id, :version, :subject, :applies_to, :statement]

    with {:ok, rows} <- SemanticRead.match_all(effective(label_id), query, :fact, fields) do
      {:ok, Enum.map(rows, &effective_fact/1)}
    end
  end

  defp effective_fact(%{version: revision} = row) do
    row
    |> Map.delete(:version)
    |> Map.put(:revision_id, revision)
  end

  defp effective(label_id) do
    profile = ChunkIndex.profile()

    visible_library(label_id)
    |> join(:left, [r, _f], t in DocumentBlock,
      on: t.revision_id == r.document_revision_id and t.role == :title and t.position == 0
    )
    |> join(:left, [r, _f], body in subquery(effective_body_subquery()),
      on: body.revision_id == r.document_revision_id
    )
    |> join(:left, [r, _f], chunk in subquery(ready_chunk_subquery(profile)),
      on: chunk.revision_id == r.document_revision_id
    )
    |> select([revision, fact, t, body, chunk], %{
      id: fact.id,
      version: revision.id,
      confirmed_at: revision.reviewed_at,
      embedding: chunk.embedding,
      subject: coalesce(t.content, ""),
      applies_to: fragment("NULL::text"),
      statement: coalesce(body.body, ""),
      text:
        fragment(
          "concat_ws(E'\\n\\n', NULLIF(btrim(?), ''), NULLIF(?, ''))",
          t.content,
          body.body
        )
    })
  end

  @doc false
  def effective_body_subquery do
    from b in DocumentBlock,
      where: b.role == :body,
      group_by: b.revision_id,
      select: %{
        revision_id: b.revision_id,
        body: fragment("string_agg(?, '' ORDER BY ?)", b.content, b.position)
      }
  end

  @doc false
  def ready_chunk_subquery(profile \\ ChunkIndex.profile()) do
    from c in Chunk,
      join: s in ChunkIndexState,
      on: s.revision_id == c.revision_id and s.index_profile == c.index_profile,
      where: c.index_profile == ^profile and s.state == :ready and not is_nil(c.embedding),
      distinct: [asc: c.revision_id],
      order_by: [asc: c.revision_id, asc: c.id],
      select: %{revision_id: c.revision_id, embedding: c.embedding}
  end

  defp visible_library(nil), do: current(:fact)

  defp visible_library(label_id) do
    binds = from b in FactLabel, where: b.label_id == ^label_id, select: b.fact_id
    where(current(:fact), [_revision, fact], fact.id in subquery(binds))
  end

  def status(%{embedding: %Pgvector{}}), do: %{state: "ready"}

  def status(%{embedding_retry_at: nil}), do: %{state: "pending"}

  def status(revision) do
    %{
      state: "failed",
      failures: revision.embedding_failures,
      retry_at: revision.embedding_retry_at
    }
  end

  def retry(revision) do
    from(r in FactRevision, where: r.id == ^revision.id and is_nil(r.embedding))
    |> Repo.update_all(set: [embedding_retry_at: nil, embedding_failures: 0])

    revision.id |> then(&Repo.get!(FactRevision, &1)) |> status()
  end

  def filter_labels(query, _type, nil), do: query

  def filter_labels(query, type, {mode, ids}) do
    where(query, [_r, f], f.id in subquery(Labels.matching_record_ids(type, mode, ids)))
  end

  def current(type) do
    from r in FactRevision,
      join: f in Fact,
      on: f.id == r.fact_id and f.current_revision_id == r.id and f.type == ^type,
      where: is_nil(f.archived_at) and r.status == :confirmed
  end

  defp query_vector(query) do
    with {:ok, vector} <- Utils.module(:ai).embed_query(query),
         {:ok, vector} <- to_vector(vector) do
      {:ok, vector}
    else
      _ -> unavailable(:query_embedding)
    end
  end

  defp to_vector(vector) when is_list(vector) and length(vector) == @dimensions do
    if Enum.all?(vector, &is_number/1) and Enum.any?(vector, &(&1 != 0)) do
      {:ok, Pgvector.new(vector)}
    else
      :error
    end
  end

  defp to_vector(_vector), do: :error

  defp rank_current(visible, query, vector, limit, retries, authorize) do
    with {:ok, candidates} <- dedicated_candidates(visible, vector),
         :ok <- authorize.(),
         {:ok, ranked} <- SemanticRead.rerank(query, candidates),
         :ok <- authorize.(),
         {:ok, latest} <- dedicated_candidates(visible, vector) do
      cond do
        latest == candidates ->
          {:ok,
           ranked
           |> Enum.sort_by(&{-&1.score, &1.id})
           |> Enum.take(limit)
           |> Enum.map(&search_result/1)}

        retries > 0 ->
          rank_current(visible, query, vector, limit, retries - 1, authorize)

        true ->
          updating()
      end
    else
      {:error, reason} = error
      when reason in [:fact_index_updating, :content_integrity_error, :forbidden, :unauthorized] ->
        error

      {:error, :ai_unavailable, _details} = error ->
        error

      _ ->
        unavailable(:rerank)
    end
  end

  defp dedicated_candidates(query, vector) do
    profile = ChunkIndex.profile()
    eligible = eligible_dedicated(query, profile)

    with :ok <- check_dedicated_readiness(eligible) do
      {:ok, recall_dedicated(eligible, profile, vector)}
    end
  end

  defp eligible_dedicated(query, profile) do
    from [r, f] in query,
      left_join: d in Document,
      on: d.id == f.document_id and not d.is_native and d.content_format == :blocks_v2,
      left_join: v in DocumentRevision,
      on: v.document_id == d.id and v.id == r.document_revision_id,
      left_join: s in ChunkIndexState,
      on: s.revision_id == v.id and s.index_profile == ^profile,
      select: %{revision: r.id, fact: f.id, physical: v.id, doc: d.id, state: s.state}
  end

  defp check_dedicated_readiness(eligible) do
    readiness = from row in subquery(eligible), select: {row.physical, row.state}

    case Repo.all(readiness) do
      [] ->
        :ok

      states ->
        cond do
          Enum.any?(states, fn {physical, _} -> is_nil(physical) end) ->
            {:error, :content_integrity_error}

          Enum.any?(states, fn {_, state} -> state == :failed end) ->
            unavailable(:fact_embedding)

          Enum.any?(states, fn {_, state} -> state != :ready end) ->
            updating()

          true ->
            :ok
        end
    end
  end

  defp recall_dedicated(eligible, profile, vector) do
    # Each role is recalled independently; distances never order the union
    # with legacy candidates. Only one text per immutable business version is reranked.
    [:body, :title]
    |> Enum.flat_map(fn role -> Repo.all(chunk_role(eligible, profile, vector, role)) end)
    |> Enum.uniq_by(& &1.id)
    |> Enum.map(fn row ->
      text = binary_part(row.content, row.start_byte, row.end_byte - row.start_byte)

      %{
        id: row.id,
        fact_id: row.fact_id,
        text: text,
        subject: "",
        applies_to: nil,
        statement: text
      }
    end)
  end

  defp chunk_role(eligible, profile, vector, role) do
    from row in subquery(eligible),
      join: c in Chunk,
      on:
        c.revision_id == row.physical and c.document_id == row.doc and c.index_profile == ^profile,
      join: b in DocumentBlock,
      on: b.id == c.document_block_id and b.revision_id == c.revision_id and b.role == ^role,
      where: not is_nil(c.embedding),
      order_by: [asc: fragment("? <=> ?", c.embedding, ^vector), asc: c.id],
      limit: @recall_limit,
      select: %{
        id: row.revision,
        fact_id: row.fact,
        content: b.content,
        start_byte: c.start_byte,
        end_byte: c.end_byte
      }
  end

  defp search_result(hit) do
    hit
    |> Map.take([:fact_id, :subject, :applies_to, :statement, :score])
    |> Map.merge(%{
      revision_id: hit.id,
      evidence: %{fact_id: hit.fact_id, revision_id: hit.id}
    })
  end

  defp updating, do: {:error, :fact_index_updating}
  defp unavailable(stage), do: {:error, :ai_unavailable, %{stage: stage}}
end
