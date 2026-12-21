defmodule RintoPMO.Cases.Snapshot do
  @moduledoc false

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Cases.Input
  alias RintoPMO.References.Guard
  alias RintoPMO.Repo

  def read(fun) do
    Repo.transact(fn ->
      case Repo.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY", []) do
        {:ok, _} -> Input.transaction_result(fun.())
        {:error, error} -> {:error, {:snapshot_start_failed, error}}
      end
    end)
    |> finish(fun)
    |> Guard.unwrap_error()
  end

  defp finish(
         {:error,
          {:snapshot_start_failed,
           %Postgrex.Error{postgres: %{code: :active_sql_transaction}} = error}},
         fun
       ) do
    # A checked-out SQL Sandbox owner already ran queries in the encompassing
    # transaction. Only its tests can fall back after rolling back the savepoint.
    if Repo.config()[:pool] == Sandbox do
      Repo.transact(fn -> Input.transaction_result(fun.()) end)
    else
      raise error
    end
  end

  defp finish({:error, {:snapshot_start_failed, error}}, _), do: raise(error)
  defp finish(result, _), do: result
end
