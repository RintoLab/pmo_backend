defmodule RintoPMO.Documents.ChunkIndex do
  @moduledoc false
  import Ecto.Query

  alias RintoPMO.Documents.{
    Chunk,
    ChunkIndexState,
    ChunkIndexWorker,
    ChunkWindows,
    Document,
    DocumentBlock,
    DocumentRevision
  }

  alias RintoPMO.Repo

  @profile "source-windows-v1:"
  @embedding_size 1024
  @embedding_batch 16

  def profile do
    @profile <> Keyword.fetch!(Application.fetch_env!(:rinto_pmo, :ai), :embedding_model)
  end

  # Called only within append's transaction. The job carries identities, not
  # another copy of the source, and is visible only after its revision commits.
  def stage(repo, revision) do
    true = repo.in_transaction?()
    profile = profile()
    chunks = Enum.flat_map(revision.blocks, &chunks(&1, revision, profile))
    state = if chunks == [], do: :ready, else: :building

    with {:ok, _} <-
           repo.insert(%ChunkIndexState{
             revision_id: revision.id,
             index_profile: profile,
             state: state
           }),
         {_count, nil} <- repo.insert_all(Chunk, chunks) do
      enqueue(revision.id, profile, state)
    end
  end

  @doc "Stage the current index profile in bounded batches without rewriting published content."
  def rebuild_batch(limit \\ 20, after_id \\ nil) when limit in 1..100 do
    query =
      from r in DocumentRevision,
        join: d in Document,
        on: d.id == r.document_id,
        where: d.is_native and d.content_format == :blocks_v2,
        order_by: r.id,
        limit: ^limit,
        select: r.id

    query = if after_id, do: where(query, [r], r.id > ^after_id), else: query
    ids = Repo.all(query)

    case rebuild_each(ids) do
      :ok ->
        {:ok,
         %{count: length(ids), next: if(length(ids) == limit, do: List.last(ids), else: nil)}}

      error ->
        error
    end
  end

  defp rebuild_each(ids) do
    Enum.reduce_while(ids, :ok, fn id, :ok ->
      case Repo.transact(&rebuild_revision(&1, id)) do
        {:ok, :ok} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp rebuild_revision(repo, id) do
    revision =
      repo.one(
        from r in DocumentRevision, where: r.id == ^id, lock: "FOR UPDATE", preload: [:blocks]
      )

    result = if revision, do: restage(repo, revision), else: :ok
    if result == :ok, do: {:ok, :ok}, else: result
  end

  # Caller must hold the lock for the owning published surface: a revision
  # lock for ordinary D2, or the typed current-record lock for knowledge.
  @doc false
  def restage(repo, %DocumentRevision{id: id} = revision) do
    true = repo.in_transaction?()
    profile = profile()

    case repo.one(state(id, profile)) do
      nil ->
        stage(repo, revision)

      %ChunkIndexState{state: :ready} ->
        :ok

      %ChunkIndexState{state: pending} when pending in [:building, :failed] ->
        enqueue(id, profile, :building)
    end
  end

  defp chunks(block, revision, profile) do
    for {start, stop} <- ChunkWindows.ranges(block.role, block.content) do
      %{
        id: UUIDv7.generate(),
        document_id: revision.document_id,
        revision_id: revision.id,
        document_block_id: block.id,
        start_byte: start,
        end_byte: stop,
        index_profile: profile
      }
    end
  end

  defp enqueue(_revision_id, _profile, :ready), do: :ok

  defp enqueue(revision_id, profile, :building) do
    case Oban.insert(ChunkIndexWorker.new(%{revision_id: revision_id, index_profile: profile})) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, {:admission_unavailable, %{}}}
    end
  end

  @doc false
  def fill(revision_id, index_profile, embed) do
    case Repo.one(state(revision_id, index_profile)) do
      %ChunkIndexState{state: status} when status in [:building, :failed] ->
        fill_incomplete(revision_id, index_profile, embed)

      _ ->
        :ok
    end
  end

  defp fill_incomplete(revision_id, index_profile, embed) do
    with true <- index_profile == profile(),
         {:ok, vectors} <- revision_id |> source_rows(index_profile) |> embed_all(embed) do
      complete(revision_id, index_profile, vectors)
    else
      false -> {:error, :embedding_profile_unavailable}
      {:error, _} = error -> error
    end
  end

  defp source_rows(revision_id, index_profile) do
    Repo.all(
      from c in Chunk,
        join: b in DocumentBlock,
        on: b.id == c.document_block_id and b.revision_id == c.revision_id,
        where: c.revision_id == ^revision_id and c.index_profile == ^index_profile,
        order_by: [b.position, c.start_byte],
        select: {c.id, c.start_byte, c.end_byte, b.content}
    )
  end

  defp embed_all(rows, embed) do
    rows
    |> Enum.chunk_every(@embedding_batch)
    |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
      with {:ok, texts} <- sources(batch),
           {:ok, vectors} <- embed.(texts),
           true <- valid_vectors?(vectors, length(batch)) do
        ids = Enum.map(batch, &elem(&1, 0))
        {:cont, {:ok, Enum.zip(ids, vectors) ++ acc}}
      else
        false -> {:halt, {:error, :invalid_embedding_response}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp sources(rows) do
    Enum.reduce_while(rows, {:ok, []}, &extract_source/2)
    |> case do
      {:ok, texts} -> {:ok, Enum.reverse(texts)}
      other -> other
    end
  end

  defp extract_source({_id, start, stop, source}, {:ok, acc})
       when start >= 0 and stop > start and stop <= byte_size(source) do
    text = binary_part(source, start, stop - start)

    if String.valid?(text),
      do: {:cont, {:ok, [text | acc]}},
      else: {:halt, {:error, :invalid_chunk_range}}
  end

  defp extract_source(_row, _acc), do: {:halt, {:error, :invalid_chunk_range}}

  defp valid_vectors?(vectors, count) when is_list(vectors) do
    length(vectors) == count and
      Enum.all?(vectors, fn vector ->
        is_list(vector) and length(vector) == @embedding_size and Enum.all?(vector, &is_number/1)
      end)
  end

  defp valid_vectors?(_other, _count), do: false

  defp complete(revision_id, index_profile, vectors) do
    case Repo.transact(fn repo -> complete_locked(repo, revision_id, index_profile, vectors) end) do
      {:ok, :ok} -> :ok
      {:error, _} = error -> error
    end
  end

  defp complete_locked(repo, revision_id, index_profile, vectors) do
    case repo.one(from s in state(revision_id, index_profile), lock: "FOR UPDATE") do
      %ChunkIndexState{state: status} = group when status in [:building, :failed] ->
        written =
          Enum.sum_by(vectors, fn {id, vector} ->
            {count, _} =
              repo.update_all(from(c in Chunk, where: c.id == ^id), set: [embedding: vector])

            count
          end)

        expected =
          repo.aggregate(
            from(c in Chunk,
              where: c.revision_id == ^revision_id and c.index_profile == ^index_profile
            ),
            :count
          )

        if written == expected do
          repo.update!(Ecto.Changeset.change(group, state: :ready))
          {:ok, :ok}
        else
          {:error, :incomplete_chunk_index}
        end

      _ ->
        {:ok, :ok}
    end
  end

  def record_failure(revision_id, index_profile) do
    Repo.update_all(from(s in state(revision_id, index_profile), where: s.state != :ready),
      set: [state: :failed]
    )

    :ok
  end

  defp state(revision_id, index_profile),
    do:
      from(s in ChunkIndexState,
        where: s.revision_id == ^revision_id and s.index_profile == ^index_profile
      )
end
