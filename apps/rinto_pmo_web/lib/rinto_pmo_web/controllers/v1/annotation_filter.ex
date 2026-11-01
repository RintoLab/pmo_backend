defmodule RintoPMOWeb.V1.AnnotationFilter do
  @moduledoc """
  Reads an annotation list's filters out of request parameters.

  Shared by `RintoPMOWeb.V1.AnnotationController` and the MCP document tools.
  `confirmed` is one boolean with two spellings in the CLI; over HTTP it is the
  query parameter `confirmed=true|false`, and over MCP it is a typed boolean
  converted back to that string.
  """

  @spec parse(map()) :: {:ok, map()} | {:error, :bad_request, map()}
  def parse(params) do
    with {:ok, filter} <- block_id_filter(params) do
      confirmed_filter(params, filter)
    end
  end

  defp confirmed_filter(params, filter) do
    case Map.get(params, "confirmed") do
      nil -> {:ok, filter}
      "true" -> {:ok, Map.put(filter, :confirmed, true)}
      "false" -> {:ok, Map.put(filter, :confirmed, false)}
      _invalid -> {:error, :bad_request, %{"confirmed" => ["is invalid"]}}
    end
  end

  defp block_id_filter(params) do
    case Map.get(params, "block_id") do
      nil ->
        {:ok, %{}}

      "none" ->
        {:ok, %{block_id: nil}}

      value ->
        case UUIDv7.cast(value) do
          {:ok, block_id} -> {:ok, %{block_id: block_id}}
          :error -> {:error, :bad_request, %{"block_id" => ["is invalid"]}}
        end
    end
  end
end
