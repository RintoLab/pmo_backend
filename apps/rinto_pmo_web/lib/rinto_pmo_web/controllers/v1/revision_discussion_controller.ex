defmodule RintoPMOWeb.V1.RevisionDiscussionController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents.RevisionDiscussion
  alias RintoPMO.Knowledge.Discussion, as: KnowledgeDiscussion
  alias RintoPMO.Requirements.Discussion, as: RequirementDiscussion
  alias RintoPMO.Reviews.Discussion, as: DraftBookDiscussion
  alias RintoPMOWeb.DraftBookAttachment
  alias RintoPMOWeb.MCP.{Caller, Servers.All}
  alias RintoPMOWeb.Plugs.ActorToken
  alias RintoPMOWeb.V1.{AnnotationFilter, AnnotationJSON, AnnotationReplyJSON}

  def index(conn, %{"document_id" => doc_id, "revision_id" => rev_id} = params) do
    with {:ok, filter} <- AnnotationFilter.parse(params),
         {:ok, annotations} <-
           RevisionDiscussion.list_annotations(caller(conn), doc_id, rev_id, filter) do
      conn
      |> put_view(json: AnnotationJSON)
      |> render(:index, annotations: annotations)
    end
  end

  def show(conn, %{
        "document_id" => doc_id,
        "revision_id" => rev_id,
        "annotation_id" => annotation_id
      }) do
    with {:ok, annotation} <-
           RevisionDiscussion.get_annotation(caller(conn), doc_id, rev_id, annotation_id) do
      conn
      |> put_view(json: AnnotationJSON)
      |> render(:show, annotation: annotation)
    end
  end

  def create(conn, %{"document_id" => doc_id, "revision_id" => rev_id}) do
    case RevisionDiscussion.create_annotation(caller(conn), doc_id, rev_id, conn.body_params) do
      {:ok, :committed} ->
        conn |> put_status(:created) |> json(%{data: %{result: "committed"}})

      {:ok, annotation} ->
        conn
        |> put_status(:created)
        |> put_view(json: AnnotationJSON)
        |> render(:show, annotation: annotation)

      error ->
        error
    end
  end

  def update(conn, %{
        "document_id" => doc_id,
        "revision_id" => rev_id,
        "annotation_id" => annotation_id
      }) do
    case RevisionDiscussion.update_annotation(
           caller(conn),
           doc_id,
           rev_id,
           annotation_id,
           conn.body_params
         ) do
      {:ok, :committed} ->
        json(conn, %{data: %{result: "committed"}})

      {:ok, annotation} ->
        conn
        |> put_view(json: AnnotationJSON)
        |> render(:show, annotation: annotation)

      error ->
        error
    end
  end

  def delete(conn, %{
        "document_id" => doc_id,
        "revision_id" => rev_id,
        "annotation_id" => annotation_id
      }) do
    with {:ok, :deleted} <-
           RevisionDiscussion.delete_annotation(caller(conn), doc_id, rev_id, annotation_id) do
      send_resp(conn, :no_content, "")
    end
  end

  def create_reply(conn, %{
        "document_id" => doc_id,
        "revision_id" => rev_id,
        "annotation_id" => annotation_id
      }) do
    case RevisionDiscussion.create_reply(
           caller(conn),
           doc_id,
           rev_id,
           annotation_id,
           conn.body_params
         ) do
      {:ok, :committed} ->
        conn |> put_status(:created) |> json(%{data: %{result: "committed"}})

      {:ok, reply} ->
        conn
        |> put_status(:created)
        |> put_view(json: AnnotationReplyJSON)
        |> render(:show, reply: reply)

      error ->
        error
    end
  end

  def update_reply(conn, %{
        "document_id" => doc_id,
        "revision_id" => rev_id,
        "annotation_id" => annotation_id,
        "reply_id" => reply_id
      }) do
    case RevisionDiscussion.update_reply(
           caller(conn),
           doc_id,
           rev_id,
           annotation_id,
           reply_id,
           conn.body_params
         ) do
      {:ok, :committed} ->
        json(conn, %{data: %{result: "committed"}})

      {:ok, reply} ->
        conn
        |> put_view(json: AnnotationReplyJSON)
        |> render(:show, reply: reply)

      error ->
        error
    end
  end

  def delete_reply(conn, %{
        "document_id" => doc_id,
        "revision_id" => rev_id,
        "annotation_id" => annotation_id,
        "reply_id" => reply_id
      }) do
    with {:ok, :deleted} <-
           RevisionDiscussion.delete_reply(
             caller(conn),
             doc_id,
             rev_id,
             annotation_id,
             reply_id
           ) do
      send_resp(conn, :no_content, "")
    end
  end

  def confirm(conn, %{
        "document_id" => doc_id,
        "revision_id" => rev_id,
        "annotation_id" => annotation_id
      }) do
    case RevisionDiscussion.confirm_annotation(
           caller(conn),
           doc_id,
           rev_id,
           annotation_id,
           conn.body_params
         ) do
      {:ok, :committed} ->
        json(conn, %{data: %{result: "committed"}})

      {:ok, annotation} ->
        conn
        |> put_view(json: AnnotationJSON)
        |> render(:show, annotation: annotation)

      error ->
        error
    end
  end

  def unconfirm(conn, %{
        "document_id" => doc_id,
        "revision_id" => rev_id,
        "annotation_id" => annotation_id
      }) do
    case RevisionDiscussion.unconfirm_annotation(caller(conn), doc_id, rev_id, annotation_id) do
      {:ok, :committed} ->
        json(conn, %{data: %{result: "committed"}})

      {:ok, annotation} ->
        conn
        |> put_view(json: AnnotationJSON)
        |> render(:show, annotation: annotation)

      error ->
        error
    end
  end

  def prepare_upload(conn, %{"document_id" => doc_id, "revision_id" => rev_id}) do
    with {:ok, grant} <-
           RevisionDiscussion.prepare_upload(caller(conn), doc_id, rev_id, conn.body_params) do
      conn |> put_status(:created) |> json(%{data: grant})
    end
  end

  def attachment(conn, %{"document_id" => doc_id, "revision_id" => rev_id, "attachment_id" => key}) do
    path = conn.path_params

    with {:ok, file, bytes} <-
           RevisionDiscussion.download_attachment(
             caller(conn),
             doc_id,
             rev_id,
             path["annotation_id"],
             path["reply_id"],
             key
           ) do
      DraftBookAttachment.send_bytes(conn, file, bytes)
    end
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
             {:ok, file, bytes} <- download_mcp_target(ctx, where, root, reply, key) do
          DraftBookAttachment.send_bytes(conn, file, bytes)
        end

      {:error, :unavailable} ->
        {:error, :mcp_token_store_unavailable}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp download_mcp_target(ctx, {:physical, doc_id, rev_id}, root, reply, key) do
    RevisionDiscussion.download_attachment(
      Caller.requirement_caller(ctx),
      doc_id,
      rev_id,
      root,
      reply,
      key
    )
  end

  defp download_mcp_target(ctx, {:requirement, id, rid}, root, reply, key) do
    RequirementDiscussion.download(Caller.requirement_caller(ctx), {id, rid}, root, reply, key)
  end

  defp download_mcp_target(ctx, {type, _, _} = target, root, reply, key)
       when type in [:fact, :habit] do
    KnowledgeDiscussion.download(Caller.requirement_caller(ctx), target, root, reply, key)
  end

  defp download_mcp_target(ctx, target, root, reply, key) do
    DraftBookDiscussion.download(Caller.draft_book_caller(ctx), target, root, reply, key)
  end

  defp caller(conn), do: ActorToken.draft_book_caller(conn)
end
