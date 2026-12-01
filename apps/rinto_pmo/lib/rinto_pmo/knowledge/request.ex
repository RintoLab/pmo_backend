defmodule RintoPMO.Knowledge.Request do
  @moduledoc false
  use RintoPMO, :context

  # The unique key reserves the request inside the business transaction.
  # Contenders wait for the winner, and rollback releases a failed reservation.
  def run(operation, scope, request_id, input, write) do
    fingerprint = :crypto.hash(:sha256, :erlang.term_to_binary(input, [:deterministic]))

    key = %{operation: operation, scope: scope, request_id: request_id}

    Repo.transact(fn ->
      case reserve(key, fingerprint) do
        {1, _} -> store_result(key, write.())
        {0, _} -> replay(key, fingerprint)
      end
    end)
  end

  defp store_result(key, {:ok, result}) do
    Repo.update_all(lookup(key), set: [result: result])
    {:ok, result}
  end

  defp store_result(_key, {:error, _reason} = error), do: error

  defp replay(key, fingerprint) do
    case Repo.one!(select(lookup(key), [r], {r.fingerprint, r.result})) do
      {^fingerprint, result} -> {:ok, result}
      {_other, _result} -> {:error, :request_id_conflict}
    end
  end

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
