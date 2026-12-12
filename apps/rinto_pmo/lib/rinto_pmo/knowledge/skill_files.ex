defmodule RintoPMO.Knowledge.SkillFiles do
  @moduledoc "Validates a whole Skill file snapshot without rewriting paths or contents."

  alias RintoPMO.Knowledge.{Change, Input}

  @entry "skill.md"

  def parse(files) when is_list(files) do
    with {:ok, rows} <- Change.map_all(files, &parse_file/1),
         :ok <- check_paths(Enum.map(rows, & &1.normalized_path)) do
      {:ok, rows}
    end
  end

  def parse(_), do: Input.invalid(:files, "must be an array")

  # Never trust a stored path or depend on the database collation for ZIP order.
  def validate_for_export(files) do
    case parse(files) do
      {:ok, rows} -> {:ok, Enum.sort_by(rows, & &1.path)}
      _ -> {:error, :internal_server_error}
    end
  end

  defp parse_file(%{"path" => path, "content" => content} = file) when map_size(file) == 2,
    do: parse_file(%{path: path, content: content})

  defp parse_file(%{path: path, content: content} = file) when map_size(file) == 2 do
    with :ok <- check_path(path),
         :ok <- check_content(content) do
      key = path |> String.normalize(:nfc) |> String.downcase() |> String.normalize(:nfc)
      {:ok, Map.put(file, :normalized_path, key)}
    end
  end

  defp parse_file(_), do: Input.invalid(:files, "each file requires only path and content")

  defp check_content(content) do
    if is_binary(content) and String.valid?(content) and not String.contains?(content, <<0>>),
      do: :ok,
      else: Input.invalid(:files, "content must be UTF-8 without NUL")
  end

  defp check_path(path) do
    cond do
      not is_binary(path) or byte_size(path) not in 1..512 or not String.valid?(path) ->
        Input.invalid(:files, "path must be 1–512 UTF-8 bytes")

      Regex.match?(~r/\A(?:\/|[A-Za-z]:)|[\\\x00-\x1f\x7f]/, path) ->
        Input.invalid(:files, "path must be relative without backslashes or control characters")

      not Enum.all?(String.split(path, "/"), &valid_segment?/1) ->
        Input.invalid(
          :files,
          "invalid path segment (expected 1–255 bytes, no . or .. or edge whitespace)"
        )

      true ->
        :ok
    end
  end

  defp valid_segment?(part) do
    byte_size(part) in 1..255 and part not in [".", ".."] and String.trim(part) == part
  end

  defp check_paths(paths) do
    occupied = MapSet.new([@entry | paths])

    cond do
      Enum.any?(paths, &(&1 == @entry or String.starts_with?(&1, @entry <> "/"))) ->
        Input.invalid(:files, "SKILL.md is reserved")

      MapSet.size(occupied) != length(paths) + 1 ->
        Input.invalid(:files, "duplicate normalized path")

      Enum.any?(paths, &file_ancestor?(&1, occupied)) ->
        Input.invalid(:files, "file and directory paths conflict")

      true ->
        :ok
    end
  end

  defp file_ancestor?(path, occupied) do
    Enum.any?(:binary.matches(path, "/"), fn {offset, _} ->
      MapSet.member?(occupied, binary_part(path, 0, offset))
    end)
  end
end
