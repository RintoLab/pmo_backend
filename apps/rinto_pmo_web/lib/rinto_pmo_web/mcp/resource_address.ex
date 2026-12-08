defmodule RintoPMOWeb.MCP.ResourceAddress do
  @moduledoc false

  alias RintoPMO.References
  alias RintoPMO.References.Web

  @knowledge ~w(fact habit skill)
  @history "include_revisions=true"

  @type identity :: {String.t(), String.t(), String.t() | nil, boolean()}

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

  defp canonical(type, key) when type in @knowledge do
    case String.split(key, "?", parts: 3) do
      [id] -> knowledge(type, id, nil)
      [id, query] -> knowledge(type, id, query)
      _ -> :error
    end
  end

  defp canonical(type, key) do
    with true <- Regex.match?(~r/\A[a-z][a-z_]*\z/, type),
         true <- Regex.match?(~r/\A[a-zA-Z0-9_.~-]+\z/, key),
         {:ok, ref} <- References.parse(uri(type, key)) do
      case References.types()[type] do
        %{key: :id} when type != "attachment" -> identity(type, key, nil, false)
        _ -> {:ok, {type, ref.key, nil, false}}
      end
    else
      _ -> :error
    end
  end

  defp page(%URI{path: "/facts", query: query}) when is_binary(query) do
    case String.split(query, "&", parts: 3) do
      ["fact=" <> id] -> knowledge("fact", id, nil)
      ["fact=" <> id, @history] -> knowledge("fact", id, @history)
      [@history, "fact=" <> id] -> knowledge("fact", id, @history)
      _ -> :error
    end
  end

  defp page(%URI{path: "/habits/" <> id, query: query}), do: knowledge("habit", id, query)
  defp page(%URI{path: "/skills/" <> id, query: query}), do: knowledge("skill", id, query)

  defp page(uri) do
    case Web.page_identity(uri) do
      {:ok, ref, parent} -> {:ok, {ref.type, ref.key, parent, false}}
      {:error, _} -> :error
    end
  end

  defp knowledge(type, id, nil), do: identity(type, id, nil, false)
  defp knowledge(type, id, @history), do: identity(type, id, nil, true)
  defp knowledge(_type, _id, _query), do: :error

  defp identity(type, id, parent, history?) when byte_size(id) == 36 do
    with {:ok, id} <- Ecto.UUID.cast(id), do: {:ok, {type, id, parent, history?}}
  end

  defp identity(_type, _id, _parent, _history?), do: :error

  def uri(type, id, history? \\ false) do
    suffix = if history?, do: "?" <> @history, else: ""
    "rinto://#{type}/#{id}#{suffix}"
  end
end
