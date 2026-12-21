defmodule RintoPMO.Documents.ChunkWindows do
  @moduledoc false

  # A conservative byte budget independent of the number of codepoints.
  @budget 2048
  @delimiters [". ", "? ", "! ", "。", "！", "？", "；"]

  def ranges(:title, source),
    do: if(String.trim(source) == "", do: [], else: [{0, byte_size(source)}])

  def ranges(:body, source), do: ranges(:body, source, @budget)

  @doc false
  def ranges(:body, source, budget) when budget >= 4 do
    if String.trim(source) == "", do: [], else: windows(source, budget, 0, [])
  end

  defp windows("", _budget, _start, acc), do: Enum.reverse(acc)

  defp windows(source, budget, start, acc) when byte_size(source) <= budget,
    do: Enum.reverse([{start, start + byte_size(source)} | acc])

  defp windows(source, budget, start, acc) do
    max_end = before_continuation(source, budget)
    prefix = binary_part(source, 0, max_end)

    length =
      last_boundary(prefix, ["\r\n", "\n", "\r"]) || last_boundary(prefix, @delimiters) || max_end

    <<_chunk::binary-size(^length), rest::binary>> = source
    windows(rest, budget, start + length, [{start, start + length} | acc])
  end

  # Binary offsets at the starts of UTF-8 codepoints (never in a continuation).
  defp before_continuation(source, offset) do
    case :binary.at(source, offset) do
      byte when byte in 128..191 -> before_continuation(source, offset - 1)
      _ -> offset
    end
  end

  defp last_boundary(prefix, patterns) do
    case List.last(:binary.matches(prefix, patterns)) do
      nil -> nil
      {offset, width} -> offset + width
    end
  end
end
