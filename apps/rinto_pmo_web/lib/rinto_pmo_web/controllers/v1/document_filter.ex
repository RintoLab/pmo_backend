defmodule RintoPMOWeb.V1.DocumentFilter do
  @moduledoc """
  Reads a document list's filters out of request parameters.

  Shared by `RintoPMOWeb.V1.DocumentController` and the MCP document tools, so
  both answer the same question about the same parameters with the same
  refusals. The parameters are strings because that is what a query string
  carries; the MCP side converts its typed arguments to this shape rather than
  keeping a second parser that could drift from this one.
  """

  alias RintoPMO.Documents.Document

  @statuses Map.new(Document.statuses(), &{Atom.to_string(&1), &1})

  @spec parse(map()) :: {:ok, map()} | {:error, :bad_request, map()}
  def parse(params) do
    with {:ok, filter} <- project_filter(params) do
      status_filter(filter, params)
    end
  end

  defp project_filter(params) do
    case Map.get(params, "project_id") do
      nil -> {:ok, %{}}
      "none" -> {:ok, %{project: :unassigned}}
      project_id -> cast_project_id(project_id)
    end
  end

  defp cast_project_id(project_id) do
    case UUIDv7.cast(project_id) do
      {:ok, project_id} -> {:ok, %{project: project_id}}
      :error -> {:error, :bad_request, %{project_id: ["is invalid"]}}
    end
  end

  defp status_filter(filter, params) do
    case Map.get(params, "status") do
      nil ->
        {:ok, filter}

      value ->
        case Map.fetch(@statuses, value) do
          {:ok, status} -> {:ok, Map.put(filter, :status, status)}
          :error -> {:error, :bad_request, %{status: ["is invalid"]}}
        end
    end
  end
end
