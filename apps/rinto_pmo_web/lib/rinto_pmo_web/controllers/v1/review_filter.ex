defmodule RintoPMOWeb.V1.ReviewFilter do
  @moduledoc "Shared REST and MCP review filters."

  def parse(params) do
    with {:ok, q} <- query(params),
         {:ok, archived} <- archived(params["archived"]),
         {:ok, status} <- status(params["status"]) do
      {:ok, %{q: q, archived: archived, status: status}}
    end
  end

  def query(params) do
    case Map.get(params, "q", "") do
      value when is_binary(value) -> {:ok, String.trim(value)}
      _value -> {:error, :bad_request, %{q: ["must be a string"]}}
    end
  end

  defp archived(value) when value in [nil, false, "false"], do: {:ok, false}
  defp archived(value) when value in [true, "true"], do: {:ok, true}
  defp archived(_value), do: {:error, :bad_request, %{archived: ["must be a boolean"]}}

  defp status(nil), do: {:ok, nil}
  defp status("open"), do: {:ok, :open}
  defp status("completed"), do: {:ok, :completed}
  defp status(_value), do: {:error, :bad_request, %{status: ["must be open or completed"]}}
end
