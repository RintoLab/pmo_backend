defmodule RintoPMO.Cases.Paging do
  @moduledoc false

  alias RintoPMO.Cases.Input

  def limit(nil, default), do: {:ok, default}
  def limit(value, _) when is_integer(value) and value in 1..50, do: {:ok, value}
  def limit(_, _), do: Input.invalid(:limit, "must be between 1 and 50")

  def fingerprint(scope) do
    :crypto.hash(:sha256, :erlang.term_to_binary(scope, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  def cursor(nil, _scope), do: {:ok, nil}

  def cursor(value, scope) when is_binary(value) and byte_size(value) <= 768 do
    with {:ok, json} <- Base.url_decode64(value, padding: false),
         {:ok, %{"scope" => ^scope, "key" => key}} <- JSON.decode(json),
         true <- is_list(key) do
      {:ok, key}
    else
      _ -> invalid_cursor()
    end
  end

  def cursor(_, _), do: invalid_cursor()
  def invalid_cursor, do: Input.invalid(:cursor, "does not match this query")

  def page(rows, limit, scope, key) do
    {items, rest} = Enum.split(rows, limit)
    next = if rest != [], do: encode(scope, key.(List.last(items)))
    {items, next}
  end

  defp encode(scope, key) do
    JSON.encode!(%{scope: scope, key: key})
    |> Base.url_encode64(padding: false)
  end
end
