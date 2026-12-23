defmodule RintoPMOWeb.MCP.ResourceAddress do
  @moduledoc false

  alias RintoPMO.References
  alias RintoPMO.References.Web
  alias RintoPMOWeb.MCP.KnowledgeRead
  alias RintoPMOWeb.RequirementContentPage

  @knowledge ~w(fact habit skill)
  @full_view_types ~w(fact habit)
  @history "include_revisions=true"

  @type selectors :: %{
          optional(:include_revisions) => true,
          optional(:view) => String.t(),
          optional(:page) => String.t(),
          optional(:revision_id) => String.t(),
          optional(:cursor) => String.t(),
          optional(:scope) => String.t()
        }
  @type identity :: {String.t(), String.t(), String.t() | nil, selectors()}

  @spec parse(String.t()) :: {:ok, identity()} | :error
  def parse("rinto://" <> address) do
    case String.split(address, "/", parts: 3) do
      [type, key] -> canonical(type, key)
      _ -> :error
    end
  end

  def parse("https://" <> _ = input) do
    case Web.local_https(input) do
      {:ok, uri} -> page(uri)
      {:error, _} -> :error
    end
  end

  def parse(_), do: :error

  defp canonical("case", key) do
    case String.split(key, "?", parts: 3) do
      [id] -> case_identity(id, nil)
      [id, query] -> case_identity(id, query)
      _ -> :error
    end
  end

  defp canonical("requirement", key) do
    case String.split(key, "?", parts: 3) do
      [id] ->
        identity("requirement", id, nil, %{})

      [id, query] when query != "" ->
        with {:ok, selectors} <- RequirementContentPage.selectors(query),
             do: identity("requirement", id, nil, selectors)

      _ ->
        :error
    end
  end

  defp canonical(type, key) when type in @knowledge do
    case String.split(key, "?", parts: 3) do
      [id] -> knowledge(type, id, [])
      [id, query] -> knowledge(type, id, query_terms(query))
      _ -> :error
    end
  end

  defp canonical(type, key) do
    with true <- Regex.match?(~r/\A[a-z][a-z_]*\z/, type),
         true <- Regex.match?(~r/\A[a-zA-Z0-9_.~-]+\z/, key),
         {:ok, ref} <- References.parse(uri(type, key)) do
      case References.types()[type] do
        %{key: :id} when type != "attachment" -> identity(type, key, nil, %{})
        _ -> {:ok, {type, ref.key, nil, %{}}}
      end
    else
      _ -> :error
    end
  end

  defp page(%URI{path: "/facts", query: query}) when is_binary(query) do
    case Enum.split_with(query_terms(query), &String.starts_with?(&1, "fact=")) do
      {["fact=" <> id], terms} -> knowledge("fact", id, terms)
      _ -> :error
    end
  end

  defp page(%URI{path: "/habits/" <> id, query: query}),
    do: knowledge("habit", id, query_terms(query))

  defp page(%URI{path: "/skills/" <> id, query: query}),
    do: knowledge("skill", id, query_terms(query))

  defp page(%URI{path: "/cases/" <> id, query: query}), do: case_identity(id, query)

  defp page(uri) do
    case Web.page_identity(uri) do
      {:ok, ref, parent} -> {:ok, {ref.type, ref.key, parent, %{}}}
      {:error, _} -> :error
    end
  end

  defp case_identity(id, nil), do: identity("case", id, nil, %{})
  defp case_identity(id, "scope=content"), do: identity("case", id, nil, %{scope: "content"})
  defp case_identity(_, _), do: :error

  defp query_terms(nil), do: []
  defp query_terms(query), do: String.split(query, "&", parts: 7)

  defp knowledge(type, id, terms) when type in @full_view_types do
    with {:ok, selectors} <- KnowledgeRead.uri_selectors(terms),
         do: identity(type, id, nil, selectors)
  end

  defp knowledge(type, id, terms) do
    with {:ok, selectors} <- selectors(type, terms, %{}) do
      identity(type, id, nil, selectors)
    end
  end

  defp selectors(_type, [], selected), do: {:ok, selected}

  defp selectors(type, [@history | rest], selected)
       when not is_map_key(selected, :include_revisions),
       do: selectors(type, rest, Map.put(selected, :include_revisions, true))

  defp selectors(_type, _terms, _selected), do: :error

  defp identity(type, id, parent, selectors) when byte_size(id) == 36 do
    with {:ok, id} <- Ecto.UUID.cast(id), do: {:ok, {type, id, parent, selectors}}
  end

  defp identity(_type, _id, _parent, _selectors), do: :error

  def uri(type, id, selectors \\ %{}) do
    base = "rinto://#{type}/#{id}"

    case uri_query(type, selectors) do
      "" -> base
      terms -> base <> "?" <> terms
    end
  end

  defp uri_query("case", %{scope: "content"}), do: "scope=content"

  defp uri_query("requirement", %{page: _} = selectors),
    do: URI.encode_query(Map.take(selectors, [:page, :cursor]))

  defp uri_query(type, selectors) when type in @full_view_types,
    do: KnowledgeRead.uri_query(selectors)

  defp uri_query(_type, %{include_revisions: _}), do: @history
  defp uri_query(_type, _selectors), do: ""
end
