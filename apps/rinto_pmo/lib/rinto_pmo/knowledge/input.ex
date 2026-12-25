defmodule RintoPMO.Knowledge.Input do
  @moduledoc false

  def parse(params, fields) when is_map(params) do
    case Map.keys(params) -- Enum.map(fields, &elem(&1, 0)) do
      [] ->
        collect(fields, params)

      _ ->
        invalid(:fields, "contains an unexpected field")
    end
  end

  def invalid(field, message), do: {:error, :validation_error, %{field => [message]}}

  defp collect(fields, params) do
    Enum.reduce_while(fields, {:ok, %{}}, fn {key, spec}, {:ok, result} ->
      case value(Map.fetch(params, key), spec) do
        {:ok, field} -> {:cont, {:ok, Map.put(result, key, field)}}
        :error -> {:halt, invalid(key, "is missing or invalid")}
      end
    end)
  end

  defp value(:error, {:default, _spec, default}), do: {:ok, default}
  defp value(value, {:default, spec, _default}), do: value(value, spec)
  defp value({:ok, nil}, {:nullable, _spec}), do: {:ok, nil}
  defp value(value, {:nullable, spec}), do: value(value, spec)

  defp value({:ok, text}, :nonblank) when is_binary(text), do: validate_text(text, :nonblank)

  defp value({:ok, text}, {kind, max}) when kind in [:text, :nonblank] and is_binary(text) do
    if byte_size(text) <= max, do: validate_text(text, kind), else: :error
  end

  defp value({:ok, id}, :id) when is_binary(id) and byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, String.downcase(id)}
      :error -> :error
    end
  end

  defp value({:ok, ids}, :ids) when is_list(ids) and ids != [] do
    with {:ok, ids} <- Enum.reduce_while(ids, {:ok, []}, &collect_id/2) do
      {:ok, ids |> Enum.uniq() |> Enum.sort()}
    end
  end

  defp value({:ok, boolean}, :boolean) when is_boolean(boolean), do: {:ok, boolean}

  defp value({:ok, integer}, {:integer, range}) when is_integer(integer) do
    if integer in range, do: {:ok, integer}, else: :error
  end

  defp value({:ok, choice}, {:enum, choices}) do
    if choice in choices, do: {:ok, choice}, else: :error
  end

  defp value(_value, _spec), do: :error

  defp validate_text(text, kind) do
    if String.valid?(text) and not String.contains?(text, <<0>>) and
         (kind == :text or String.trim(text) != ""),
       do: {:ok, text},
       else: :error
  end

  defp collect_id(id, {:ok, ids}) do
    case value({:ok, id}, :id) do
      {:ok, id} -> {:cont, {:ok, [id | ids]}}
      :error -> {:halt, :error}
    end
  end
end
