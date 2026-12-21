defmodule RintoPMOWeb.V1.RequirementBodyDiscussionController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Requirements.Discussion
  alias RintoPMOWeb.DraftBookAttachment
  alias RintoPMOWeb.Plugs.ActorToken

  def index(conn, _params), do: respond(conn, Discussion.list(caller(conn), target(conn)))

  def show(conn, _params),
    do: respond(conn, Discussion.list(caller(conn), target(conn), conn.path_params["aid"]))

  def create(conn, _params),
    do:
      respond(
        put_status(conn, :created),
        Discussion.create(caller(conn), target(conn), conn.body_params)
      )

  def reply(conn, _params) do
    result =
      Discussion.reply(
        caller(conn),
        target(conn),
        conn.path_params["aid"],
        conn.body_params
      )

    respond(put_status(conn, :created), result)
  end

  def confirm(conn, _params), do: close(conn, true)
  def reopen(conn, _params), do: close(conn, false)

  def attachment(conn, _params) do
    %{"attachment_id" => key} = path = conn.path_params

    with {:ok, file, bytes} <-
           Discussion.download(
             caller(conn),
             target(conn),
             path["aid"],
             path["reply_id"],
             key
           ),
         do: DraftBookAttachment.send_bytes(conn, file, bytes)
  end

  defp close(conn, ended?) do
    respond(
      conn,
      Discussion.confirm(caller(conn), target(conn), conn.path_params["aid"], ended?)
    )
  end

  defp target(conn) do
    %{"id" => requirement_id, "rid" => revision_id} = conn.path_params
    {requirement_id, revision_id}
  end

  defp caller(conn), do: ActorToken.draft_book_caller(conn)
  defp respond(conn, {:ok, value}), do: json(conn, %{data: value})
  defp respond(_conn, error), do: error
end
