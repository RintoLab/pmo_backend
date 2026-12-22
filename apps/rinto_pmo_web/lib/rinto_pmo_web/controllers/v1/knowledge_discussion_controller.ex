defmodule RintoPMOWeb.V1.KnowledgeDiscussionController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Knowledge.Discussion
  alias RintoPMOWeb.{DraftBookAttachment, Plugs.ActorToken}

  def index(conn, _opts), do: respond(conn, Discussion.list(caller(conn), target(conn)))

  def show(conn, _opts),
    do: respond(conn, Discussion.list(caller(conn), target(conn), root(conn)))

  def create(conn, _opts),
    do:
      respond(
        put_status(conn, :created),
        Discussion.create(caller(conn), target(conn), conn.body_params)
      )

  def reply(conn, _opts),
    do:
      respond(
        put_status(conn, :created),
        Discussion.reply(caller(conn), target(conn), root(conn), conn.body_params)
      )

  def close(conn, _opts),
    do: respond(conn, Discussion.close(caller(conn), target(conn), root(conn), true))

  def reopen(conn, _opts),
    do: respond(conn, Discussion.close(caller(conn), target(conn), root(conn), false))

  def download(conn, _opts) do
    with {:ok, file, bytes} <-
           Discussion.download(
             caller(conn),
             target(conn),
             root(conn),
             conn.path_params["reply_id"],
             conn.path_params["attachment_id"]
           ) do
      DraftBookAttachment.send_bytes(conn, file, bytes)
    end
  end

  defp respond(conn, {:ok, data}),
    do: conn |> put_resp_header("cache-control", "no-store") |> json(%{data: data})

  defp respond(_, error), do: error

  defp target(conn),
    do: {conn.private.knowledge_type, conn.path_params["id"], conn.path_params["rid"]}

  defp root(conn), do: conn.path_params["aid"]
  defp caller(conn), do: ActorToken.draft_book_caller(conn)
end
