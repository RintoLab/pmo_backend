defmodule RintoPMOWeb.V1.LabelFilterParams do
  @moduledoc """
  Shared parser for document label filter parameters (`label_ids` and `label_match`)
  across REST query strings and MCP tool arguments.
  """

  @max_ids 50
  @max_csv_bytes @max_ids * 37 - 1
  @matches %{"any" => "any", "all" => "all"}

  @type parsed :: %{optional(:label_ids) => [String.t()], optional(:label_match) => String.t()}
  @type invalid :: {:error, :bad_request, map()}

  @spec parse_rest(String.t(), map()) :: {:ok, parsed()} | invalid()
  def parse_rest(query_string, params) when is_binary(query_string) and is_map(params) do
    with :ok <- unique_query_keys(query_string, ["label_ids", "label_match"]) do
      parse_pair(
        Map.has_key?(params, "label_ids"),
        Map.get(params, "label_ids"),
        Map.has_key?(params, "label_match"),
        Map.get(params, "label_match"),
        :csv
      )
    end
  end

  @spec parse_mcp(map()) :: {:ok, parsed()} | invalid()
  def parse_mcp(args) when is_map(args) do
    has_ids = Map.has_key?(args, "label_ids") and not is_nil(Map.get(args, "label_ids"))
    has_match = Map.has_key?(args, "label_match") and not is_nil(Map.get(args, "label_match"))

    cond do
      Map.has_key?(args, "label_ids") and is_nil(Map.get(args, "label_ids")) ->
        invalid(:label_ids)

      Map.has_key?(args, "label_match") and is_nil(Map.get(args, "label_match")) ->
        invalid(:label_match)

      true ->
        parse_pair(
          has_ids,
          Map.get(args, "label_ids"),
          has_match,
          Map.get(args, "label_match"),
          :list
        )
    end
  end

  defp parse_pair(false, _ids, false, _match, _mode), do: {:ok, %{}}
  defp parse_pair(false, _ids, true, _match, _mode), do: invalid(:label_match)

  defp parse_pair(true, raw_ids, has_match, raw_match, mode) do
    with {:ok, ids} <- parse_ids(raw_ids, mode),
         {:ok, match} <- parse_match(has_match, raw_match) do
      {:ok, %{label_ids: ids, label_match: match}}
    end
  end

  defp parse_ids(value, :csv)
       when is_binary(value) and byte_size(value) in 36..@max_csv_bytes do
    parts = String.split(value, ",")

    if length(parts) in 1..@max_ids do
      cast_uuids(parts)
    else
      invalid(:label_ids)
    end
  end

  defp parse_ids(_value, :csv), do: invalid(:label_ids)

  defp parse_ids(values, :list) when is_list(values) and values != [] do
    if length(values) <= @max_ids do
      cast_uuids(values)
    else
      invalid(:label_ids)
    end
  end

  defp parse_ids(_values, :list), do: invalid(:label_ids)

  defp cast_uuids(values) do
    values
    |> Enum.reduce_while([], fn raw, acc ->
      with true <- is_binary(raw) and byte_size(raw) == 36,
           {:ok, uuid} <- Ecto.UUID.cast(raw) do
        {:cont, [uuid | acc]}
      else
        _ -> {:halt, :invalid}
      end
    end)
    |> case do
      :invalid -> invalid(:label_ids)
      ids -> {:ok, ids |> Enum.reverse() |> Enum.uniq()}
    end
  end

  defp parse_match(false, _), do: {:ok, "any"}

  defp parse_match(true, value) when is_binary(value) do
    case Map.fetch(@matches, value) do
      {:ok, mode} -> {:ok, mode}
      :error -> invalid(:label_match)
    end
  end

  defp parse_match(true, _), do: invalid(:label_match)

  defp unique_query_keys(query_string, keys) do
    counts =
      query_string
      |> URI.query_decoder()
      |> Enum.reduce(%{}, fn {k, _v}, acc ->
        if k in keys, do: Map.update(acc, k, 1, &(&1 + 1)), else: acc
      end)

    case Enum.find(keys, &(Map.get(counts, &1, 0) > 1)) do
      nil -> :ok
      dup -> {:error, :bad_request, %{String.to_atom(dup) => ["must not be repeated"]}}
    end
  rescue
    ArgumentError -> {:error, :bad_request, %{query: ["is invalid"]}}
  end

  defp invalid(field), do: {:error, :bad_request, %{field => ["is invalid"]}}
end
