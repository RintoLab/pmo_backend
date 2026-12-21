defmodule RintoPMO.Cases.Input do
  @moduledoc false

  def invalid(field, reason), do: {:error, :validation_error, %{field => [reason]}}

  def transaction_result({:error, code, details}), do: {:error, {code, details}}
  def transaction_result(result), do: result

  def id(value, field) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> invalid(field, "must be a UUID")
    end
  end

  def id(_, field), do: invalid(field, "must be a UUID")

  def keys(attrs, allowed) when is_map(attrs) do
    if Enum.all?(Map.keys(attrs), &(&1 in allowed)),
      do: :ok,
      else: invalid(:request, "contains unexpected fields")
  end

  def keys(_, _), do: invalid(:request, "must be an object")

  def title(value) do
    with :ok <- text(value, :title) do
      if byte_size(value) <= 240 and not String.contains?(value, ["\r", "\n"]),
        do: :ok,
        else: invalid(:title, "must be a single line of at most 240 UTF-8 bytes")
    end
  end

  def text(value, field) when is_binary(value) do
    if String.valid?(value) and :binary.match(value, <<0>>) == :nomatch and
         String.trim(value) != "",
       do: :ok,
       else: invalid(field, "must be nonblank UTF-8 without NUL")
  end

  def text(_, field), do: invalid(field, "must be nonblank UTF-8 without NUL")

  def correction(attrs) do
    with :ok <- keys(attrs, ~w(base_revision_id title block_ops)),
         {:ok, base} <- id(attrs["base_revision_id"], :base_revision_id),
         :ok <- edit_fields(attrs),
         :ok <- operations(Map.get(attrs, "block_ops", [])) do
      {:ok, base}
    end
  end

  defp edit_fields(%{"title" => title}), do: title(title)
  defp edit_fields(%{"block_ops" => [_ | _]}), do: :ok
  defp edit_fields(_), do: invalid(:block_ops, "provide a title or at least one block operation")

  defp operations(ops) when is_list(ops) do
    ops
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {op, index}, :ok ->
      if operation?(op),
        do: {:cont, :ok},
        else:
          {:halt,
           {:error, :validation_error,
            %{operation_index: index, reason: "invalid block operation"}}}
    end)
  end

  defp operations(_), do: invalid(:block_ops, "must be an array")

  defp operation?(%{"op" => op} = attrs) do
    case fields(op) do
      {required, extra} ->
        Enum.all?(required, &Map.has_key?(attrs, &1)) and keys(attrs, required ++ extra) == :ok

      nil ->
        false
    end
  end

  defp operation?(_), do: false

  defp fields("update"), do: {~w(op block_id content), []}
  defp fields("delete"), do: {~w(op block_id), []}

  defp fields("insert_after"),
    do: {~w(op client_ref content), ~w(after_block_id after_client_ref)}

  defp fields("move_after"), do: {~w(op block_id), ~w(after_block_id after_client_ref)}
  defp fields(_), do: nil
end
