defmodule RintoPMO.Knowledge.Request do
  @moduledoc false
  use RintoPMO, :context

  @private [log: false, telemetry_event: nil]

  # The unique key reserves the request inside the business transaction.
  # Contenders wait for the winner, and rollback releases a failed reservation.
  def run(operation, scope, request_id, input, write) do
    with {:ok, {_outcome, result}} <- run_with_status(operation, scope, request_id, input, write),
         do: {:ok, result}
  end

  def run_with_status(operation, scope, request_id, input, write) do
    fingerprint = fingerprint(input)
    key = %{operation: operation, scope: scope, request_id: request_id}

    Repo.transact(fn ->
      case reserve(key, fingerprint) do
        {1, _} -> store_result(key, write.())
        {0, _} -> replay(key, fingerprint)
      end
    end)
  end

  defp store_result(key, {:ok, result}) do
    Repo.update_all(lookup(key), [set: [result: result]], @private)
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
    case Repo.one(select(lookup(key), [r], {r.fingerprint, r.result}), @private) do
      {^fingerprint, result} when not is_nil(result) -> {:ok, result}
      _ -> :miss
    end
  end

  defp fingerprint(input),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(input, [:deterministic]))

  defp reserve(key, fingerprint) do
    Repo.insert_all("knowledge_requests", [Map.put(key, :fingerprint, fingerprint)],
      log: false,
      telemetry_event: nil,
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
