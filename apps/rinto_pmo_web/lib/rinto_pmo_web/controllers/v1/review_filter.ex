defmodule RintoPMOWeb.V1.ReviewFilter do
  @moduledoc "Shared REST and MCP review filters."
  alias RintoPMO.Projects

  def parse(params) do
    with {:ok, q} <- query(params),
         {:ok, archived} <- archived(params["archived"]),
         {:ok, project_id} <- project(params["project_slug"]) do
      {:ok, %{q: q, archived: archived, project_id: project_id}}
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

  defp project(nil), do: {:ok, nil}

  defp project(slug) when is_binary(slug) and slug != "",
    do: {:ok, Projects.get_project_by_slug!(slug).id}

  defp project(_value), do: {:error, :bad_request, %{project_slug: ["is invalid"]}}
end
