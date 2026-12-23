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
  @worker_batch_size 5
  @worker_timeout_ms 30_000

  def fill(type \\ :fact) do
    rows =
      current(type)
      |> legacy()
      |> missing()
      |> where(
        [revision],
        is_nil(revision.embedding_retry_at) or revision.embedding_retry_at <= ^DateTime.utc_now()
      )
      |> order_by([revision], asc_nulls_first: revision.embedding_retry_at, asc: revision.id)
      |> limit(@worker_batch_size)
      |> index_rows()
      |> Repo.all()

    outcomes = fill_rows(rows)

    cond do
      :error in outcomes -> {:failed, :fact_embedding_unavailable}
      length(rows) == @worker_batch_size -> :full
      rows == [] -> :empty
      true -> :done
    end
  end

  def fill_revision(id) do
    row =
      from(r in FactRevision, where: r.id == ^id and is_nil(r.document_revision_id))
      |> missing()
      |> index_rows()
      |> Repo.one()

    case row do
      nil ->
        :ok

      row ->
        case record_embedding(row, embed(row.text)) do
          :ok -> :ok
          :error -> {:error, :fact_embedding_unavailable}
        end
    end
  end

  defp fill_rows(rows) do
    answers =
      Task.Supervisor.async_stream_nolink(
        RintoPMO.TaskSupervisor,
        rows,
        fn row -> embed(row.text) end,
        max_concurrency: @worker_batch_size,
        timeout: @worker_timeout_ms,
        on_timeout: :kill_task
      )

    rows
    |> Enum.zip(answers)
    |> Enum.map(fn
      {row, {:ok, answer}} -> record_embedding(row, answer)
      {row, {:exit, _reason}} -> record_embedding(row, :error)
    end)
  end

  def search(label_id, query, limit) do
    visible = visible_library(label_id)

    if Repo.exists?(visible) do
      with :ok <- complete_index(legacy(visible)),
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
      with :ok <- index_ready(legacy(visible)),
           {:ok, vector} <- query_vector(query) do
        rank_current(visible, query, vector, limit, 1, authorize)
      end
    else
      {:ok, []}
    end
  end

  defp allow_read, do: :ok

  defp index_ready(visible) do
    case Repo.one(
           visible
           |> missing()
           |> order_by([r], desc_nulls_last: r.embedding_retry_at)
           |> limit(1)
           |> select([r], {r.id, r.embedding_retry_at})
         ) do
      nil ->
        :ok

      {_, retry_at} ->
        if retry_at && DateTime.after?(retry_at, DateTime.utc_now()),
          do: unavailable(:fact_embedding),
          else: updating()
    end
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
    visible_library(label_id)
    |> select([revision, fact], %{
      id: fact.id,
      version: revision.id,
      confirmed_at: revision.reviewed_at,
      embedding: revision.embedding,
      subject: revision.subject,
      applies_to: revision.applies_to,
      statement: revision.statement,
      text:
        fragment(
          "concat_ws(E'\\n\\n', ?, CASE WHEN btrim(?) <> '' THEN ? END, ?)",
          revision.subject,
          revision.applies_to,
          revision.applies_to,
          revision.statement
        )
    })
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

  defp missing(query), do: where(query, [revision], is_nil(revision.embedding))
  defp legacy(query), do: where(query, [_r, f], f.content_source == :legacy)

  defp index_rows(query) do
    select(query, [revision], %{
      id: revision.id,
      embedding_failures: revision.embedding_failures,
      embedding_retry_at: revision.embedding_retry_at,
      text:
        fragment(
          "concat_ws(E'\\n\\n', CASE WHEN ? IS NOT NULL THEN NULLIF(?, '') ELSE ? END, ?, ?)",
          revision.habit_content_seq,
          revision.subject,
          revision.subject,
          revision.applies_to,
          revision.statement
        )
    })
  end

  defp complete_index(visible) do
    max_rows = config(:sync_rows)
    now = DateTime.utc_now()

    rows =
      visible
      |> missing()
      |> order_by([revision], desc_nulls_last: revision.embedding_retry_at, asc: revision.id)
      |> limit(^(max_rows + 1))
      |> index_rows()
      |> Repo.all()

    cond do
      Enum.any?(rows, &cooling_down?(&1, now)) -> unavailable(:fact_embedding)
      length(rows) > max_rows -> updating()
      true -> embed_with_budget(rows)
    end
  end

  defp cooling_down?(%{embedding_retry_at: nil}, _now), do: false
  defp cooling_down?(%{embedding_retry_at: at}, now), do: DateTime.after?(at, now)

  defp embed_with_budget([]), do: :ok

  defp embed_with_budget(rows) do
    deadline = System.monotonic_time(:millisecond) + config(:sync_ms)

    Enum.reduce_while(rows, :ok, fn row, :ok ->
      remaining = deadline - System.monotonic_time(:millisecond)

      case timed_embedding(row.text, remaining) do
        :timeout -> {:halt, updating()}
        answer -> row |> record_embedding(answer) |> sync_result()
      end
    end)
  end

  defp sync_result(:ok), do: {:cont, :ok}
  defp sync_result(:error), do: {:halt, unavailable(:fact_embedding)}

  defp timed_embedding(_text, remaining) when remaining <= 0, do: :timeout

  defp timed_embedding(text, remaining) do
    task = Task.Supervisor.async_nolink(RintoPMO.TaskSupervisor, fn -> embed(text) end)

    case Task.yield(task, remaining) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      {:exit, _} -> :error
      nil -> :timeout
    end
  end

  defp embed(text) do
    with {:ok, [vector]} <- Utils.module(:ai).embed_documents([text]),
         {:ok, vector} <- to_vector(vector) do
      {:ok, vector}
    else
      _ -> :error
    end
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

  defp record_embedding(%{id: id}, {:ok, vector}) do
    from(r in FactRevision, where: r.id == ^id and is_nil(r.embedding))
    |> Repo.update_all(set: [embedding: vector, embedding_failures: 0, embedding_retry_at: nil])

    :ok
  end

  defp record_embedding(row, :error) do
    attempts = row.embedding_failures + 1

    delay =
      min(
        config(:retry_initial_seconds) * Integer.pow(2, min(attempts - 1, 16)),
        config(:retry_max_seconds)
      )

    retry_at = DateTime.add(DateTime.utc_now(), delay, :second)

    from(r in FactRevision,
      where:
        r.id == ^row.id and is_nil(r.embedding) and
          r.embedding_failures == ^row.embedding_failures,
      where:
        fragment(
          "? IS NOT DISTINCT FROM ?",
          r.embedding_retry_at,
          type(^row.embedding_retry_at, :utc_datetime_usec)
        )
    )
    |> Repo.update_all(set: [embedding_failures: attempts, embedding_retry_at: retry_at])

    :error
  end

  defp rank_current(visible, query, vector, limit, retries, authorize) do
    with {:ok, candidates} <- mixed_snapshot(visible, vector),
         :ok <- authorize.(),
         {:ok, ranked} <- SemanticRead.rerank(query, candidates),
         :ok <- authorize.(),
         {:ok, latest} <- mixed_snapshot(visible, vector) do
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

  defp mixed_snapshot(visible, vector) do
    dedicated = where(visible, [_r, f], f.content_source == :dedicated)

    with {:ok, old} <- snapshot(legacy(visible), vector),
         {:ok, new} <- dedicated_candidates(dedicated, vector) do
      {:ok, old ++ new}
    end
  end

  defp dedicated_candidates(query, vector) do
    profile = ChunkIndex.profile()

    eligible =
      from [r, f] in query,
        left_join: d in Document,
        on: d.id == f.document_id and not d.is_native and d.content_format == :blocks_v2,
        left_join: v in DocumentRevision,
        on: v.document_id == d.id and v.id == r.document_revision_id,
        left_join: s in ChunkIndexState,
        on: s.revision_id == v.id and s.index_profile == ^profile,
        select: %{revision: r.id, fact: f.id, physical: v.id, doc: d.id, state: s.state}

    recall_when_ready(eligible, profile, vector)
  end

  defp recall_when_ready(eligible, profile, vector) do
    readiness = from row in subquery(eligible), select: {row.physical, row.state}

    case Repo.all(readiness) do
      [] ->
        {:ok, []}

      states ->
        cond do
          Enum.any?(states, fn {physical, _} -> is_nil(physical) end) ->
            {:error, :content_integrity_error}

          Enum.any?(states, fn {_, state} -> state == :failed end) ->
            unavailable(:fact_embedding)

          Enum.any?(states, fn {_, state} -> state != :ready end) ->
            updating()

          true ->
            {:ok, recall_dedicated(eligible, profile, vector)}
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

  # Both readiness and recall are evaluated by the same statement. The outer
  # join keeps the readiness row even when there is no visible fact.
  defp snapshot(visible, vector) do
    incomplete =
      visible
      |> missing()
      |> select([r], %{id: r.id, retry_at: r.embedding_retry_at})
      |> order_by([r], desc_nulls_last: r.embedding_retry_at)
      |> limit(1)

    nearest =
      visible
      |> where([revision], not is_nil(revision.embedding))
      |> order_by([revision],
        asc: fragment("? <=> ?", revision.embedding, ^vector),
        asc: revision.id
      )
      |> limit(@recall_limit)
      |> index_rows()
      |> select_merge([revision, fact], %{
        fact_id: fact.id,
        subject: revision.subject,
        applies_to: revision.applies_to,
        statement: revision.statement,
        distance: fragment("? <=> ?", revision.embedding, ^vector)
      })

    rows =
      Repo.all(
        from snapshot in fragment("(SELECT 1)"),
          left_join: pending in subquery(incomplete),
          on: true,
          left_join: hit in subquery(nearest),
          on: is_nil(pending.id),
          order_by: [asc: hit.distance, asc: hit.id],
          select: {pending.id, pending.retry_at, hit}
      )

    case rows do
      [{pending, retry_at, _}] when not is_nil(pending) ->
        if retry_at && DateTime.after?(retry_at, DateTime.utc_now()),
          do: unavailable(:fact_embedding),
          else: updating()

      _ ->
        # An outer-joined projection can be a map with every field nil.
        # Do not send the placeholder to rerank when no legacy hits exist.
        {:ok, for({nil, nil, %{id: id} = row} <- rows, is_binary(id), do: row)}
    end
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

  defp config(key), do: :rinto_pmo |> Application.fetch_env!(__MODULE__) |> Keyword.fetch!(key)
end
