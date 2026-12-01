defmodule RintoPMO.MulticaChat.Message do
  @moduledoc "Encodes PMO composer references into the message Multica persists."

  alias RintoPMO.References

  @mention ~r/\[([^\]\r\n]+)\]\(reference#([0-9]+)\)/

  @spec content(String.t(), [map()]) :: {:ok, String.t()} | {:error, :invalid_request}
  def content(body, refs) when is_binary(body) and is_list(refs) do
    with {:ok, urls} <- destinations(refs),
         {:ok, text} <- render(body, urls),
         false <- String.trim(text) == "" do
      {:ok, text}
    else
      _invalid -> {:error, :invalid_request}
    end
  end

  def content(_body, _refs), do: {:error, :invalid_request}

  defp destinations(refs) do
    refs
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, %{}}, fn {ref, index}, {:ok, urls} ->
      case destination(ref) do
        {:ok, url} -> {:cont, {:ok, Map.put(urls, Integer.to_string(index), url)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp destination(%{"type" => "project", "slug" => slug}), do: uri("project", slug)

  defp destination(%{"type" => type, "id" => id})
       when type != "project" and is_binary(id) and byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uri(type, uuid)
      :error -> :error
    end
  end

  defp destination(_ref), do: :error

  defp uri(type, key) when is_binary(type) and is_binary(key) do
    with {:ok, ref} <- References.parse("rinto://#{type}/#{key}"),
         true <- References.linkable?(ref) do
      {:ok, References.to_uri(ref)}
    else
      _invalid -> :error
    end
  end

  defp uri(_type, _key), do: :error

  defp render(body, urls) do
    used = for [_full, _label, index] <- Regex.scan(@mention, body), into: MapSet.new(), do: index

    if Enum.all?(used, &Map.has_key?(urls, &1)) do
      text =
        Regex.replace(@mention, body, fn _match, label, index ->
          "[#{label}](#{Map.fetch!(urls, index)})"
        end)

      # Page-bound refs can arrive without a visible mention. Put them in the
      # same persisted message, not in a session-wide prelude or a side table.
      unmentioned =
        for index <- indices(map_size(urls)), not MapSet.member?(used, index) do
          "<#{Map.fetch!(urls, index)}>"
        end

      {:ok, Enum.join([text | unmentioned], "\n\n")}
    else
      :error
    end
  end

  defp indices(0), do: []
  defp indices(count), do: Enum.map(0..(count - 1), &Integer.to_string/1)
end
