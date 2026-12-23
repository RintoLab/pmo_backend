defmodule RintoPMOWeb.DraftBookAttachment do
  @moduledoc false

  import Plug.Conn
  alias RintoPMO.{Attachments, Reviews.Discussion}
  alias RintoPMO.Knowledge.Discussion, as: KnowledgeDiscussion
  alias RintoPMO.Requirements.Discussion, as: RequirementDiscussion
  alias RintoPMOWeb.{Endpoint, MCP.Caller}

  @salt "draft-book-attachment-download:v1"
  @ttl 300

  def grant(ctx, target, root, reply, key) do
    with {:ok, _row} <- locate(ctx, target, root, reply, key) do
      ticket =
        Phoenix.Token.encrypt(Endpoint, @salt, {ctx.auth.credential_id, target, root, reply, key})

      {:ok,
       %{
         url: Endpoint.url() <> "/mcp/attachment-download/" <> ticket,
         expires_in: @ttl,
         requires_auth: true
       }}
    end
  end

  defp locate(ctx, {:requirement, id, rid}, root, reply, key),
    do: RequirementDiscussion.locate(Caller.requirement_caller(ctx), {id, rid}, root, reply, key)

  defp locate(ctx, {type, _, _} = target, root, reply, key) when type in [:fact, :habit],
    do: KnowledgeDiscussion.locate(Caller.requirement_caller(ctx), target, root, reply, key)

  defp locate(ctx, target, root, reply, key),
    do: Discussion.locate(Caller.draft_book_caller(ctx), target, root, reply, key)

  def open(credential, ticket) when byte_size(ticket) <= 2_048 do
    case Phoenix.Token.decrypt(Endpoint, @salt, ticket, max_age: @ttl) do
      {:ok, {^credential, target, root, reply, key}} -> {:ok, target, root, reply, key}
      _ -> {:error, :not_found}
    end
  end

  def open(_, _), do: {:error, :not_found}

  def send_bytes(conn, row, bytes) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header(
      "content-disposition",
      if(Attachments.validated_image?(row), do: "inline", else: "attachment")
    )
    |> put_resp_content_type(Attachments.served_content_type(row), nil)
    |> send_resp(200, bytes)
  end
end
