defmodule RintoPMOWeb.V1.MessageFilter do
  @moduledoc """
  Reads a message page's bounds out of request parameters.

  Shared by `RintoPMOWeb.V1.MessageController` and the MCP topic tools. Both
  bounds are optional; absent means every message, which is what the context
  does with an empty option map.
  """

  @spec parse(map()) :: {:ok, map()} | {:error, :bad_request, map()}
  def parse(params) do
    with {:ok, opts} <- after_position(params) do
      limit(params, opts)
    end
  end

  defp after_position(params) do
    case Map.get(params, "after_position") do
      nil ->
        {:ok, %{}}

      value ->
        case Integer.parse(to_string(value)) do
          {position, ""} when position >= 0 -> {:ok, %{after_position: position}}
          _invalid -> {:error, :bad_request, %{"after_position" => ["is invalid"]}}
        end
    end
  end

  defp limit(params, opts) do
    case Map.get(params, "limit") do
      nil ->
        {:ok, opts}

      value ->
        case Integer.parse(to_string(value)) do
          {limit, ""} when limit in 1..200 -> {:ok, Map.put(opts, :limit, limit)}
          _invalid -> {:error, :bad_request, %{"limit" => ["must be between 1 and 200"]}}
        end
    end
  end
end
