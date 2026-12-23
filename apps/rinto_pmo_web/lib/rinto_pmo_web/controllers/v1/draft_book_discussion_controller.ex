defmodule RintoPMOWeb.V1.DraftBookDiscussionController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Knowledge.Discussion, as: KnowledgeDiscussion
  alias RintoPMO.Requirements.Discussion, as: RequirementDiscussion
  alias RintoPMO.Reviews.Discussion
  alias RintoPMOWeb.DraftBookAttachment
  alias RintoPMOWeb.MCP.{Caller, Servers.All}
  alias RintoPMOWeb.Plugs.ActorToken

  def list(conn, _params), do: respond(conn, Discussion.list(caller(conn), target(conn)))

  def show(conn, _params),
    do:
      respond(
        conn,
        Discussion.list(caller(conn), target(conn), conn.path_params["annotation_id"])
      )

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
        conn.path_params["annotation_id"],
        conn.body_params
      )

    respond(put_status(conn, :created), result)
  end

  def confirm(conn, _), do: close(conn, true)
  def reopen(conn, _), do: close(conn, false)

  defp close(conn, ended?) do
    respond(
      conn,
      Discussion.confirm(caller(conn), target(conn), conn.path_params["annotation_id"], ended?)
    )
  end

  def attachment(conn, _params) do
    %{"attachment_id" => key} = path = conn.path_params

    with {:ok, file, bytes} <-
           Discussion.download(
             caller(conn),
             target(conn),
             path["annotation_id"],
             path["reply_id"],
             key
           ),
         do: DraftBookAttachment.send_bytes(conn, file, bytes)
  end

  def mcp_attachment(conn, %{"ticket" => ticket}) do
    allowed = Application.fetch_env!(:rinto_pmo_web, :mcp_allowed_hosts)
    allowed = if allowed == :localhost, do: ["localhost", "127.0.0.1", "::1"], else: allowed

    if conn.host in allowed,
      do: authenticated_attachment(conn.assigns[:mcp_authorization], ticket, conn),
      else: {:error, :forbidden}
  end

  defp authenticated_attachment(authorization, ticket, conn) do
    case authorization do
      {:ok, authorization} ->
        auth = %{actor_id: authorization.actor.id, credential_id: authorization.credential_id}
        ctx = %{auth: auth, server: All.server([])}

        with {:ok, where, root, reply, key} <-
               DraftBookAttachment.open(auth.credential_id, ticket),
             {:ok, file, bytes} <- download(ctx, where, root, reply, key),
             do: DraftBookAttachment.send_bytes(conn, file, bytes)

      {:error, :unavailable} ->
        {:error, :mcp_token_store_unavailable}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp download(ctx, {:requirement, id, rid}, root, reply, key),
    do:
      RequirementDiscussion.download(
        Caller.requirement_caller(ctx),
        {id, rid},
        root,
        reply,
        key
      )

  defp download(ctx, {type, _, _} = target, root, reply, key) when type in [:fact, :habit],
    do: KnowledgeDiscussion.download(Caller.requirement_caller(ctx), target, root, reply, key)

  defp download(ctx, target, root, reply, key),
    do: Discussion.download(Caller.draft_book_caller(ctx), target, root, reply, key)

  defp target(conn) do
    %{"id" => book, "document_id" => item, "revision_id" => version} = conn.path_params
    {book, item, version}
  end

  defp caller(conn), do: ActorToken.draft_book_caller(conn)
  defp respond(conn, {:ok, value}), do: json(conn, %{data: value})
  defp respond(_conn, error), do: error
end
