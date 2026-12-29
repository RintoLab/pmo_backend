defmodule RintoPMO.DotenvParser do
  @moduledoc """
  Dotenvy parser wrapper that isolates per-entry parser state.

  `Dotenvy.Parser` in `dotenvy 1.2.1` turns off `interpolate?` when opening a
  single-quoted value or `'''` heredoc and does not reset it when moving to the
  next key, causing subsequent unquoted lines to skip `${VAR}` interpolation and
  `$()` command hooks. Splitting by dotenv entry boundaries and delegating each
  entry to `Dotenvy.Parser.parse/3` keeps single-quoted values literal while
  ensuring every following entry starts with fresh parser state.
  """

  @behaviour Dotenvy

  @impl true
  @spec parse(binary(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def parse(contents, vars \\ %{}, opts \\ []) when is_binary(contents) and is_map(vars) do
    contents
    |> split_entries()
    |> Enum.reduce_while({:ok, vars}, fn entry, {:ok, acc} ->
      case Dotenvy.Parser.parse(entry, acc, opts) do
        {:ok, merged} -> {:cont, {:ok, merged}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp split_entries(contents), do: do_split(contents, [])

  defp do_split("", acc), do: Enum.reverse(acc)

  defp do_split(rest, acc) do
    {entry, tail} = take_entry(rest)
    do_split(tail, [entry | acc])
  end

  defp take_entry(input) do
    case take_key_prefix(input, "") do
      {:line, line, tail} ->
        {line, tail}

      {:eq, prefix, after_eq} ->
        {ws, val_start} = take_hspaces(after_eq, "")

        case val_start do
          <<?", ?", ?", rest::binary>> ->
            take_heredoc(prefix <> ws <> <<?", ?", ?">>, <<?", ?", ?">>, rest, true)

          <<?', ?', ?', rest::binary>> ->
            take_heredoc(prefix <> ws <> <<?', ?', ?'>>, <<?', ?', ?'>>, rest, false)

          <<?", rest::binary>> ->
            {val, tail} = take_quoted(rest, ?", true, <<?">>)
            {prefix <> ws <> val, tail}

          <<?', rest::binary>> ->
            {val, tail} = take_quoted(rest, ?', false, <<?'>>)
            {prefix <> ws <> val, tail}

          _ ->
            {line_rest, tail} = take_until_newline(val_start, "")
            {prefix <> ws <> line_rest, tail}
        end
    end
  end

  defp take_key_prefix("", acc), do: {:line, acc, ""}
  defp take_key_prefix(<<?\n, tail::binary>>, acc), do: {:line, acc <> "\n", tail}
  defp take_key_prefix(<<?=, tail::binary>>, acc), do: {:eq, acc <> "=", tail}

  defp take_key_prefix(<<?#, _::binary>> = rest, acc) do
    {line_rest, tail} = take_until_newline(rest, "")
    {:line, acc <> line_rest, tail}
  end

  defp take_key_prefix(<<c::utf8, tail::binary>>, acc),
    do: take_key_prefix(tail, acc <> <<c::utf8>>)

  defp take_hspaces(<<c, tail::binary>>, acc) when c in [?\s, ?\t],
    do: take_hspaces(tail, acc <> <<c>>)

  defp take_hspaces(rest, acc), do: {acc, rest}

  defp take_heredoc(open_prefix, delim, rest, escape?) do
    {open_rest, after_open} = take_until_newline(rest, "")
    open_no_comment = open_rest |> String.split("#", parts: 2) |> hd()

    if String.trim(open_no_comment) == "" and String.ends_with?(open_rest, "\n") do
      {body_and_close, tail} = scan_heredoc_body(after_open, delim, escape?, "")
      {open_prefix <> open_rest <> body_and_close, tail}
    else
      {open_prefix <> open_rest, after_open}
    end
  end

  defp scan_heredoc_body("", _delim, _escape?, acc), do: {acc, ""}

  defp scan_heredoc_body(<<h::binary-size(3), tail::binary>>, delim, _escape?, acc)
       when h == delim do
    {rest_of_line, after_line} = take_until_newline(tail, "")
    {acc <> h <> rest_of_line, after_line}
  end

  defp scan_heredoc_body(<<?\\, c::utf8, tail::binary>>, delim, true, acc) do
    scan_heredoc_body(tail, delim, true, acc <> <<?\\, c::utf8>>)
  end

  defp scan_heredoc_body(<<c::utf8, tail::binary>>, delim, escape?, acc) do
    scan_heredoc_body(tail, delim, escape?, acc <> <<c::utf8>>)
  end

  defp take_quoted("", _q, _escape?, acc), do: {acc, ""}

  defp take_quoted(<<q, tail::binary>>, q, _escape?, acc) do
    {rest_of_line, after_line} = take_until_newline(tail, "")
    {acc <> <<q>> <> rest_of_line, after_line}
  end

  defp take_quoted(<<?\\, c::utf8, tail::binary>>, q, true, acc) do
    take_quoted(tail, q, true, acc <> <<?\\, c::utf8>>)
  end

  defp take_quoted(<<c::utf8, tail::binary>>, q, escape?, acc) do
    take_quoted(tail, q, escape?, acc <> <<c::utf8>>)
  end

  defp take_until_newline("", acc), do: {acc, ""}
  defp take_until_newline(<<?\n, tail::binary>>, acc), do: {acc <> "\n", tail}

  defp take_until_newline(<<c::utf8, tail::binary>>, acc),
    do: take_until_newline(tail, acc <> <<c::utf8>>)
end
