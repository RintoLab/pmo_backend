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
    case Map.get(params, "status") do
      nil ->
        {:ok, %{}}

      value ->
        case Map.fetch(@statuses, value) do
          {:ok, status} -> {:ok, %{status: status}}
          :error -> {:error, :bad_request, %{status: ["is invalid"]}}
        end
    end
  end
end
