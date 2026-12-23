defmodule RintoPMOWeb.V1.KnowledgeRevisionController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Knowledge.{Manuscripts, RevisionReads}
  alias RintoPMO.References.Guard
  alias RintoPMOWeb.{KnowledgeRevisionPage, Plugs.ActorToken}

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
         do: KnowledgeRevisionPage.history({:rest, caller}, type, id, args)
  end

  defp show(conn, type) do
    caller = ActorToken.draft_book_caller(conn)
    %{"id" => id, "rid" => rid} = conn.path_params
    action = fn -> exact(caller, type, id, rid, conn.query_string) end
    respond(conn, RevisionReads.authorized(caller, type, action))
  end

  defp exact(caller, type, id, rid, query) do
    with {:ok, selectors} <- exact_args(query),
         do: KnowledgeRevisionPage.exact({:rest, caller}, type, id, rid, selectors)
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

      [{"include_cases", "true"}] ->
        {:ok, %{include_cases: true}}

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
end
