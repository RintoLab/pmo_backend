defmodule RintoPMO.Documents.Scope do
  @moduledoc "Document purpose and requirement scope, shared by browsing and semantic recall."
  import Ecto.Query
  alias RintoPMO.Documents.Document

  @doc "Classifies the persisted ownership, not the request's preferred projection."
  def ownership(%Document{is_native: false}), do: :dedicated
  def ownership(%Document{requirement_id: id}) when not is_nil(id), do: :requirement
  def ownership(%Document{content_format: :blocks_v2}), do: :native
  def ownership(%Document{}), do: :legacy

  def verify_binding(%Document{} = document, attrs) do
    case ownership(document) do
      :native -> binding(document, attrs, "native", [])
      :requirement -> binding(document, attrs, "requirement", ["expected_requirement_id"])
      :legacy -> {:error, {:document_read_only, %{}}}
      :dedicated -> {:error, {:not_found, %{}}}
    end
  end

  defp binding(document, attrs, scope, extra) do
    keys = ["scope", "scope_binding_id" | extra]
    missing = Enum.reject(keys, &Map.has_key?(attrs, &1))

    cond do
      missing != [] ->
        {:error, {:intent_required, %{missing: missing}}}

      attrs["scope_binding_id"] != document.scope_binding_id or attrs["scope"] != scope ->
        scope_conflict(document, scope)

      scope == "requirement" and attrs["expected_requirement_id"] != document.requirement_id ->
        scope_conflict(document, scope)

      true ->
        :ok
    end
  end

  defp scope_conflict(document, scope) do
    {:error,
     {:document_scope_conflict,
      %{
        scope: scope,
        scope_binding_id: document.scope_binding_id,
        requirement_id: document.requirement_id
      }}}
  end

  def parse(params) do
    with {:ok, kind} <- kind(params["kind"]),
         {:ok, requirement} <- requirement(params["requirement_id"]) do
      {:ok, %{} |> put_present(:kind, kind) |> put_present(:requirement_id, requirement)}
    end
  end

  def apply(query, filters) do
    filters = Map.new(filters)
    query = where(query, [document: d], d.is_native)

    query =
      case Map.get(filters, :requirement_id) do
        "all" -> query
        value when value in [nil, "none"] -> where(query, [document: d], is_nil(d.requirement_id))
        id -> where(query, [document: d], d.requirement_id == ^id)
      end

    case Map.get(filters, :kind) do
      nil -> query
      kind -> where(query, [document: d], d.kind == ^kind)
    end
  end

  defp kind(nil), do: {:ok, nil}

  defp kind(value) do
    case Enum.find(Document.kinds(), &(Atom.to_string(&1) == value)) do
      nil -> {:error, :bad_request, %{kind: ["is invalid"]}}
      kind -> {:ok, kind}
    end
  end

  defp requirement(value) when value in [nil, "none", "all"], do: {:ok, value}

  defp requirement(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request, %{requirement_id: ["is invalid"]}}
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
