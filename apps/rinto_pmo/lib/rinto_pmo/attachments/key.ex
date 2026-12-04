defmodule RintoPMO.Attachments.Key do
  @moduledoc false

  @extension ~r/\A[a-z0-9]{1,32}\z/

  def extension_for_type(type) do
    type
    |> String.split(";", parts: 2)
    |> hd()
    |> String.trim()
    |> String.downcase()
    |> MIME.extensions()
    |> Enum.find("bin", &valid_extension?/1)
  end

  def parse(key) do
    case String.split(key, ".", parts: 2) do
      [uuid] ->
        parse_uuid(uuid, nil)

      [uuid, extension] ->
        if valid_extension?(extension), do: parse_uuid(uuid, extension), else: :error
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

  defp valid_extension?(extension), do: Regex.match?(@extension, extension)
end
