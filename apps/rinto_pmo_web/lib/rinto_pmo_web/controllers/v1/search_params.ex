defmodule RintoPMOWeb.V1.SearchParams do
  @moduledoc """
  Reads a search's options out of request parameters.

  Shared by `RintoPMOWeb.V1.SearchController` and the MCP search tool, so both
  accept the same scope, limits and archived flag and refuse the same
  combinations. The parameters are strings because that is what a query string
  carries; the MCP side converts its typed arguments to this shape.

  `q` and `type` are checked here too: a caller that has not said what it is
  searching for, or among what, has not decided either question, and neither is
  defaulted. The query itself stays out of the returned options because
  `RintoPMO.Search.search/2` takes it separately.
  """

  alias RintoPMO.Documents.Scope

  @document_types ["document", "block", "annotation"]

  @spec parse(map()) :: {:ok, keyword()} | {:error, :bad_request, map()}
  def parse(%{"q" => query, "type" => type} = params)
      when is_binary(query) and is_binary(type) do
    opts = [
      type: type,
      project_id: params["project_id"],
      include_archived: params["include_archived"] == "true"
    ]

    with {:ok, opts} <- put_positive(opts, params, "limit", :limit),
         {:ok, opts} <- put_positive(opts, params, "recall_limit", :recall_limit),
         {:ok, scope} <- Scope.parse(params),
         :ok <- validate_document_scope(type, scope) do
      {:ok, Keyword.merge(opts, Map.to_list(scope))}
    end
  end

  def parse(%{"q" => query}) when is_binary(query),
    do: {:error, :bad_request, %{type: ["can't be blank"]}}

  def parse(_params), do: {:error, :bad_request, %{q: ["can't be blank"]}}

  defp validate_document_scope(type, scope) do
    if map_size(scope) == 0 or type in @document_types,
      do: :ok,
      else:
        {:error, :bad_request,
         %{type: ["document filters require document, block or annotation"]}}
  end

  # Absent means "use the default", so only a present-and-unusable value is a
  # mistake. Zero and negative are refused rather than floored: a caller asking
  # for none of something meant something, and it was not this.
  defp put_positive(opts, params, param, key) do
    case Map.fetch(params, param) do
      :error ->
        {:ok, opts}

      {:ok, value} ->
        case Integer.parse(value) do
          {parsed, ""} when parsed > 0 -> {:ok, Keyword.put(opts, key, parsed)}
          _invalid -> {:error, :bad_request, %{key => ["is invalid"]}}
        end
    end
  end
end
