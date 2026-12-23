defmodule RintoPMO.Knowledge.ChunkRebuild do
  @moduledoc "Stages the current profile for confirmed dedicated knowledge, without changing content."

  import Ecto.Query

  alias RintoPMO.Documents.ChunkIndex
  alias RintoPMO.Knowledge.{Content, Fact, FactIndex}
  alias RintoPMO.Repo

  def batch(type, limit \\ 20, after_id \\ nil)
      when type in [:fact, :habit] and limit in 1..100 do
    query =
      from [_revision, record] in FactIndex.current(type),
        where: record.content_source == :dedicated,
        order_by: record.id,
        limit: ^limit,
        select: record.id

    query = if after_id, do: where(query, [_r, f], f.id > ^after_id), else: query
    ids = Repo.all(query)

    with :ok <- each(type, ids) do
      {:ok, %{count: length(ids), next: if(length(ids) == limit, do: List.last(ids))}}
    end
  end

  defp each(type, ids) do
    Enum.reduce_while(ids, :ok, fn id, :ok ->
      case Repo.transact(&locked(&1, type, id)) do
        {:ok, :ok} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp locked(repo, type, id) do
    # Lock the typed record before choosing the business version. We never
    # use the physical document's tail (which may be pending or rejected).
    query =
      from f in Fact.of_type(type),
        where:
          f.id == ^id and f.content_source == :dedicated and is_nil(f.archived_at) and
            not is_nil(f.current_revision_id),
        lock: "FOR UPDATE"

    case repo.one(query) do
      nil -> {:ok, :ok}
      record -> stage_current(repo, record)
    end
  end

  defp stage_current(repo, record) do
    with {:ok, %{revision: %{status: :confirmed}, physical: %{} = version}} <-
           Content.fetch(repo, record, record.current_revision_id),
         :ok <- ChunkIndex.restage(repo, version) do
      {:ok, :ok}
    else
      {:ok, _} -> {:error, :content_integrity_error}
      {:error, :not_found} -> {:error, :content_integrity_error}
      error -> error
    end
  end
end
