defmodule RintoPMO.Attachments.Key do
  @moduledoc false

  def extension_for_type(type) do
    type
    |> String.split(";", parts: 2)
    |> hd()
    |> String.trim()
    |> MIME.extensions()
    |> List.first()
  end

  def parse(key) do
    case String.split(key, ".", parts: 2) do
      [uuid] ->
        parse_uuid(uuid, nil)

      [_uuid, ""] ->
        :error

      [uuid, extension] ->
        parse_uuid(uuid, extension)
    end
  end

  defp parse_uuid(uuid, extension) when byte_size(uuid) == 36 do
    case Ecto.UUID.cast(uuid) do
      {:ok, id} -> {:ok, {id, extension}}
      :error -> :error
    end
  end

  defp parse_uuid(_uuid, _extension), do: :error

  def id(key) do
    {:ok, {id, _extension}} = parse(key)
    id
  end

  def from_record(%{id: id, extension: extension}), do: format(id, extension)
  def format(id, nil), do: id
  def format(id, extension), do: id <> "." <> extension
end
