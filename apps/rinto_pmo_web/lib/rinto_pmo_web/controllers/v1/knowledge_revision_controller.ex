defmodule RintoPMOWeb.V1.KnowledgeRevisionController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Knowledge.{Manuscripts, RevisionReads}
  alias RintoPMO.References.Guard
  alias RintoPMOWeb.{DraftBookContentPage, Endpoint, Plugs.ActorToken}

  @salt "knowledge-rest-v1"
  @max_inline_bytes 24_576

  def fact_index(conn, _), do: index(conn, :fact)
  def habit_index(conn, _), do: index(conn, :habit)
  def fact_show(conn, _), do: show(conn, :fact)
  def habit_show(conn, _), do: show(conn, :habit)
  def fact_create(conn, _), do: create(conn, :fact)
  def habit_create(conn, _), do: create(conn, :habit)
  def fact_preview(conn, _), do: preview(conn, :fact)
  def habit_preview(conn, _), do: preview(conn, :habit)

  defp index(conn, type) do
    caller = ActorToken.draft_book_caller(conn)
    action = fn -> directory(caller, type, conn.path_params["id"], conn.query_string) end
    respond(conn, RevisionReads.authorized(caller, type, action))
  end

  defp directory(caller, type, id, query) do
    with {:ok, args} <- directory_args(query),
         {:ok, record} <- RevisionReads.record(type, id),
         binding = {caller, type, id, :history},
         snapshot = RevisionReads.fingerprint(record),
         {:ok, position} <- decode(args[:cursor], binding, snapshot, nil),
         {:ok, result, next} <- RevisionReads.directory(record, Map.put(args, :after, position)),
         :ok <- RevisionReads.unchanged(record) do
      {:ok, Map.put(result, :next_cursor, encode(binding, snapshot, next))}
    end
  end

  defp show(conn, type) do
    caller = ActorToken.draft_book_caller(conn)
    %{"id" => id, "rid" => rid} = conn.path_params
    action = fn -> exact(caller, type, id, rid, conn.query_string) end
    respond(conn, RevisionReads.authorized(caller, type, action))
  end

  defp exact(caller, type, id, rid, query) do
    with {:ok, selectors} <- exact_args(query),
         {:ok, record} <- RevisionReads.record(type, id),
         {:ok, header, snapshot} <- RevisionReads.exact(record, rid),
         binding = {caller, type, id, rid, :content},
         {:ok, value} <- exact_view(header, snapshot, record, selectors, binding),
         :ok <- RevisionReads.unchanged(record) do
      {:ok, value}
    end
  end

  defp exact_view(header, snapshot, _record, selectors, _binding) when map_size(selectors) == 0 do
    result = RevisionReads.wire_content(header, snapshot)

    if header.content_source == :legacy or byte_size(JSON.encode!(result)) <= @max_inline_bytes do
      {:ok, result}
    else
      {:error, :knowledge_result_too_large, %{page: "content"}}
    end
  end

  defp exact_view(%{content_source: :legacy}, _, _, %{page: "content"}, _),
    do: {:error, :legacy_content_not_connected}

  defp exact_view(header, snapshot, record, %{page: "content"} = selectors, binding) do
    stamp = RevisionReads.fingerprint(record)

    with {:ok, position} <- decode(selectors[:cursor], binding, stamp, {0, 0}) do
      parts = Enum.map(snapshot.blocks, &{&1.role, &1.content, &1.block_id})
      {fragments, next} = DraftBookContentPage.fragment_parts(parts, position)
      {:ok, Map.merge(header, %{fragments: fragments, next_cursor: encode(binding, stamp, next)})}
    end
  end

  defp create(conn, type) do
    case Manuscripts.propose(
           ActorToken.draft_book_caller(conn),
           type,
           conn.path_params["id"],
           conn.body_params
         ) do
      {:ok, %{result: "committed"} = result} ->
        json(no_store(conn), result)

      {:ok, %{"result" => "submitted"} = receipt} ->
        respond(put_status(conn, :created), {:ok, receipt})

      answer ->
        respond(conn, answer)
    end
  end

  defp preview(conn, type),
    do:
      respond(
        conn,
        Manuscripts.preview(
          ActorToken.draft_book_caller(conn),
          type,
          conn.path_params["id"],
          conn.body_params
        )
      )

  defp respond(conn, {:ok, data}), do: json(no_store(conn), %{data: data})
  defp respond(_conn, error), do: Guard.unwrap_error(error)
  defp no_store(conn), do: put_resp_header(conn, "cache-control", "no-store")

  defp directory_args(query) do
    case pairs(query) do
      [] -> {:ok, %{}}
      [{"content_seq", seq}] -> sequence(seq)
      [{"cursor", token}] when byte_size(token) in 1..2_048 -> {:ok, %{cursor: token}}
      _ -> {:error, :bad_request}
    end
  end

  defp sequence(seq) do
    case Integer.parse(seq) do
      {num, ""} when num in 1..9_007_199_254_740_991 -> {:ok, %{content_seq: num}}
      _ -> {:error, :bad_request}
    end
  end

  defp exact_args(query) do
    case pairs(query) do
      [] ->
        {:ok, %{}}

      [{"page", "content"}] ->
        {:ok, %{page: "content"}}

      [{"cursor", token}, {"page", "content"}] when byte_size(token) in 1..2_048 ->
        {:ok, %{page: "content", cursor: token}}

      _ ->
        {:error, :bad_request}
    end
  end

  defp pairs(query) do
    query |> URI.query_decoder() |> Enum.sort()
  rescue
    ArgumentError -> :invalid
  end

  defp decode(nil, _, _, start), do: {:ok, start}

  defp decode(token, binding, snapshot, _start) do
    case Phoenix.Token.decrypt(Endpoint, @salt, token, max_age: 300) do
      {:ok, {^binding, ^snapshot, position}} -> {:ok, position}
      {:ok, {^binding, _, _}} -> {:error, :knowledge_read_changed}
      _ -> {:error, :bad_request}
    end
  end

  defp encode(_, _, nil), do: nil

  defp encode(binding, snapshot, next),
    do: Phoenix.Token.encrypt(Endpoint, @salt, {binding, snapshot, next})
end
