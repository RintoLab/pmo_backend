defmodule RintoPMO.Knowledge.Input do
  @moduledoc false

  alias RintoPMO.Knowledge.Change

  def parse(params, fields) when is_map(params) do
    case Map.keys(params) -- Enum.map(fields, &elem(&1, 0)) do
      [] ->
        collect(fields, params)

      _ ->
        invalid(:fields, "contains an unexpected field")
    end
  end

  def invalid(field, message), do: {:error, :validation_error, %{field => [message]}}

  def skill_source_fields do
    [habit_id: :id, content_seq: {:integer, 1..9_007_199_254_740_991}, fully_covered: :boolean]
  end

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

  defp value({:ok, sources}, :skill_sources) when is_list(sources) do
    fields = skill_source_fields()
    keys = Map.new(fields, fn {key, _} -> {to_string(key), key} end)

    result = Enum.reduce_while(sources, %{}, &collect_source(&1, &2, keys, fields))

    case result do
      :error -> :error
      sources -> {:ok, sources |> Map.values() |> Enum.sort_by(& &1.habit_id)}
    end
  end

  defp value({:ok, sources}, :skill_revision_sources) when is_list(sources) do
    fields = [source_id: :id, source_revision_id: :id]
    keys = %{"source_id" => :source_id, "source_revision_id" => :source_revision_id}

    with {:ok, refs} <- Change.map_all(sources, &parse_revision_source(&1, keys, fields)),
         true <- length(refs) == MapSet.size(MapSet.new(refs)) do
      {:ok, refs}
    else
      _ -> :error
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

  defp parse_revision_source(source, keys, fields) when is_map(source) do
    source |> Map.new(fn {key, value} -> {Map.get(keys, key, key), value} end) |> parse(fields)
  end

  defp parse_revision_source(_source, _keys, _fields), do: {:error, :invalid_source}

  defp collect_source(source, result, keys, fields) when is_map(source) do
    translated = Map.new(source, fn {key, value} -> {Map.get(keys, key, key), value} end)

    with {:ok, source} <- parse(translated, fields),
         false <- Map.has_key?(result, source.habit_id) do
      {:cont, Map.put(result, source.habit_id, source)}
    else
      _ -> {:halt, :error}
    end
  end

  defp collect_source(_source, _result, _keys, _fields), do: {:halt, :error}

  defp collect_id(id, {:ok, ids}) do
    case value({:ok, id}, :id) do
      {:ok, id} -> {:cont, {:ok, [id | ids]}}
      :error -> {:halt, :error}
    end
  end
end
