defmodule RintoPMO.Knowledge.Request do
  @moduledoc false
  use RintoPMO, :context

  # The unique key reserves the request inside the business transaction.
  # Contenders wait for the winner, and rollback releases a failed reservation.
  def run(operation, scope, request_id, input, write) do
    with {:ok, {_outcome, result}} <- run_with_status(operation, scope, request_id, input, write),
         do: {:ok, result}
  end

  # The caller holds the typed record lock before consulting any historical scope spelling.
  def run_with_status(operation, {:library_record, id}, request_id, input, write) do
    scope = "library/" <> id
    raw_scope = raw_library_scope(id)
    fingerprint = fingerprint(input)
    key = %{operation: operation, scope: scope, request_id: request_id}

    Repo.transact(fn ->
      matches =
        from(r in "knowledge_requests",
          where: r.operation == ^operation and r.request_id == ^request_id,
          where: fragment("lower(?)", r.scope) == ^scope or r.scope in ^raw_scope,
          distinct: true,
          limit: 2,
          select: {r.fingerprint, r.result}
        )
        |> Repo.all()

      case matches do
        [] -> run_reserved(key, fingerprint, write)
        [{^fingerprint, result}] when not is_nil(result) -> {:ok, {:replayed, result}}
        _ -> {:error, :request_id_conflict}
      end
    end)
  end

  def run_with_status(operation, scope, request_id, input, write) do
    fingerprint = fingerprint(input)
    key = %{operation: operation, scope: scope, request_id: request_id}

    Repo.transact(fn -> run_reserved(key, fingerprint, write) end)
  end

  defp run_reserved(key, fingerprint, write) do
    case reserve(key, fingerprint) do
      {1, _} -> store_result(key, write.())
      {0, _} -> replay(key, fingerprint)
    end
  end

  # Ecto also accepted raw 16-byte UUIDs. Only a value representable as SQL text
  # could have been stored as part of a legacy scope, and raw bytes are case-sensitive.
  defp raw_library_scope(id) do
    raw = Ecto.UUID.dump!(id)

    if String.valid?(raw) and not String.contains?(raw, <<0>>),
      do: ["library/" <> raw],
      else: []
  end

  defp store_result(key, {:ok, result}) do
    Repo.update_all(lookup(key), set: [result: result])
    {:ok, {:created, result}}
  end

  defp store_result(_key, {:error, _reason} = error), do: error

  defp replay(key, fingerprint) do
    case fetch_success(key, fingerprint) do
      {:ok, result} -> {:ok, {:replayed, result}}
      :miss -> {:error, :request_id_conflict}
    end
  end

  # For callers migrating the idempotency key format under the resource lock.
  def fetch_success(operation, scope, request_id, input) do
    key = %{operation: operation, scope: scope, request_id: request_id}
    fetch_success(key, fingerprint(input))
  end

  defp fetch_success(key, fingerprint) do
    case Repo.one(select(lookup(key), [r], {r.fingerprint, r.result})) do
      {^fingerprint, result} when not is_nil(result) -> {:ok, result}
      _ -> :miss
    end
  end

  defp fingerprint(input),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(input, [:deterministic]))

  defp reserve(key, fingerprint) do
    Repo.insert_all("knowledge_requests", [Map.put(key, :fingerprint, fingerprint)],
      on_conflict: :nothing,
      conflict_target: [:operation, :scope, :request_id]
    )
  end

  defp lookup(key) do
    from r in "knowledge_requests",
      where:
        r.operation == ^key.operation and r.scope == ^key.scope and
          r.request_id == ^key.request_id
  end
end
