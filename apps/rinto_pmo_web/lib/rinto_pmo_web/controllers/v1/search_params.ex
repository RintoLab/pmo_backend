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
  def parse(%{"sources" => _} = params), do: Scope.parse(params)

  def parse(%{"q" => query, "type" => type} = params)
      when is_binary(query) and is_binary(type) do
    opts = [
      type: type,
      include_archived: params["include_archived"] == "true"
    ]

    with {:ok, opts} <- put_positive(opts, params, "limit", :limit),
         {:ok, opts} <- put_positive(opts, params, "recall_limit", :recall_limit),
         {:ok, scope} <- Scope.parse(params),
         {:ok, target} <- document_scope(type, params, scope) do
      {:ok, Keyword.merge(opts, target)}
    end
  end

  def parse(%{"q" => query}) when is_binary(query),
    do: {:error, :bad_request, %{type: ["can't be blank"]}}

  def parse(_params), do: {:error, :bad_request, %{q: ["can't be blank"]}}

  defp document_scope(type, params, scope) when type in @document_types do
    case {Map.get(params, "scope", "native"), scope} do
      {"native", empty} when map_size(empty) == 0 ->
        {:ok, [scope: :native]}

      {"requirement", %{requirement_id: id}} when id not in ["none", "all"] ->
        {:ok, [scope: :requirement] ++ Map.to_list(scope)}

      {"requirement", _} ->
        {:error, :validation_error,
         %{requirement_id: ["an explicit requirement UUID is required"]}}

      {"native", _} ->
        {:error, :validation_error, %{scope: ["native search cannot take requirement filters"]}}

      _ ->
        {:error, :validation_error, %{scope: ["must be native or requirement"]}}
    end
  end

  defp document_scope(_type, params, scope)
       when map_size(scope) == 0 and not is_map_key(params, "scope"),
       do: {:ok, []}

  defp document_scope(_type, _params, _scope),
    do:
      {:error, :bad_request, %{type: ["document filters require document, block or annotation"]}}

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
