defmodule RintoPMOWeb.V1.BusinessSearchController do
  use RintoPMOWeb, :controller

  alias RintoPMO.BusinessKeywordSearch
  alias RintoPMO.Reviews.Authority
  alias RintoPMOWeb.{Endpoint, Plugs.ActorToken}

  @salt "business-search:rest:business:v1"
  @keys ~w(q sources limit cursor)

  def index(conn, _params) do
    caller = ActorToken.draft_book_caller(conn)

    with {:ok, _} <- Authority.read(caller),
         {:ok, q, sources, limit, token} <- request(conn.query_string),
         binding = {caller, :crypto.hash(:sha256, q), limit, sources},
         {:ok, previous} <- decode(token, binding) do
      search(conn, caller, binding, q, sources, limit, previous)
    end
  end

  defp search(conn, caller, binding, q, sources, limit, previous) do
    result = BusinessKeywordSearch.page(q, sources, limit, previous)

    with {:ok, _} <- Authority.read(caller),
         {:ok, {page, continuation, candidates}} <- result do
      current = verify_current(q, sources, limit, previous, page, continuation, candidates)

      with {:ok, _} <- Authority.read(caller), :ok <- current do
        json(conn, %{data: Map.put(page, :next_cursor, encode(binding, continuation))})
      end
    end
  end

  defp request(raw) do
    pairs = Enum.to_list(URI.query_decoder(raw))
    values = Map.new(pairs)

    if length(pairs) != map_size(values) or Enum.any?(Map.keys(values), &(&1 not in @keys)) do
      {:error, :bad_request}
    else
      with {:ok, q} <- query(values["q"]),
           {:ok, sources} <- sources(values["sources"]),
           {:ok, limit} <- limit(Map.get(values, "limit", "20")),
           do: {:ok, q, sources, limit, values["cursor"]}
    end
  rescue
    ArgumentError -> {:error, :bad_request}
  end

  defp verify_current(q, sources, limit, previous, page, continuation, candidates) do
    if BusinessKeywordSearch.same_candidates?(sources, candidates) do
      :ok
    else
      case BusinessKeywordSearch.page(q, sources, limit, previous) do
        {:ok, {^page, ^continuation, _}} -> :ok
        {:error, :content_integrity_error} = error -> error
        _ -> {:error, :search_changed}
      end
    end
  end

  defp sources(raw) when is_binary(raw) do
    requested = String.split(raw, ",")
    valid = BusinessKeywordSearch.sources() |> Enum.filter(&(&1 in requested))
    if length(requested) == length(valid), do: {:ok, valid}, else: sources(nil)
  end

  defp sources(_),
    do:
      validation(
        :sources,
        "select each of draft_book_item, requirement_body, fact, habit at most once"
      )

  defp query(raw) when is_binary(raw) do
    if String.valid?(raw) and :binary.match(raw, <<0>>) == :nomatch do
      q = String.trim(raw)

      if byte_size(q) in 1..4_096,
        do: {:ok, q},
        else: validation(:q, "must contain 1–4096 UTF-8 bytes after trimming")
    else
      validation(:q, "must contain UTF-8 text without NUL")
    end
  end

  defp query(_), do: validation(:q, "is required")

  defp limit(raw) do
    case Integer.parse(raw) do
      {n, ""} when n in 1..50 -> {:ok, n}
      _ -> validation(:limit, "must be an integer between 1 and 50")
    end
  end

  defp validation(field, message), do: {:error, :validation_error, %{field => [message]}}

  defp decode(nil, _), do: {:ok, nil}

  defp decode(token, binding) when byte_size(token) in 1..2_048 do
    case Phoenix.Token.decrypt(Endpoint, @salt, token, max_age: 300) do
      {:ok, {^binding, previous}} -> {:ok, previous}
      _ -> {:error, :bad_request}
    end
  end

  defp decode(_, _), do: {:error, :bad_request}

  defp encode(_, nil), do: nil
  defp encode(binding, previous), do: Phoenix.Token.encrypt(Endpoint, @salt, {binding, previous})
end
