defmodule RintoPMOWeb.DraftBookAttachment do
  @moduledoc false

  import Plug.Conn

  alias RintoPMO.{Attachments, Repo}
  alias RintoPMO.Documents.RevisionDiscussion
  alias RintoPMO.Knowledge.{Content, RevisionReads}
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Reviews.{Authority, DocumentRevision, DraftBook}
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

  def locate(ctx, target, root, reply, key) do
    caller = caller_for(ctx, target)

    with :ok <- precheck_domain_grant(caller, target),
         {:ok, {doc_id, rev_id}} <- resolve_physical(target) do
      RevisionDiscussion.locate_attachment(caller, doc_id, rev_id, root, reply, key)
    end
  end

  def download(ctx, target, root, reply, key) do
    caller = caller_for(ctx, target)

    with :ok <- precheck_domain_grant(caller, target),
         {:ok, {doc_id, rev_id}} <- resolve_physical(target) do
      RevisionDiscussion.download_attachment(caller, doc_id, rev_id, root, reply, key)
    end
  end

  defp precheck_domain_grant(caller, {type, _, _}) when type in [:fact, :habit] do
    with {:ok, auth} <- Authority.read(caller), do: Content.grant(auth, type)
  end

  defp precheck_domain_grant(_caller, _target), do: :ok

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

  defp caller_for(ctx, {:requirement, _, _}), do: Caller.requirement_caller(ctx)

  defp caller_for(ctx, {type, _, _}) when type in [:fact, :habit],
    do: Caller.requirement_caller(ctx)

  defp caller_for(ctx, {:physical, _, _}), do: Caller.requirement_caller(ctx)
  defp caller_for(ctx, _target), do: Caller.draft_book_caller(ctx)

  defp resolve_physical({:physical, doc_id, rev_id}), do: {:ok, {doc_id, rev_id}}

  defp resolve_physical({:requirement, req_id, body_rev_id}) do
    with {:ok, id} <- cast_uuid(req_id),
         %Requirement{content_source: :dedicated, document_id: doc_id}
         when is_binary(doc_id) <- Repo.get(Requirement, id) do
      {:ok, {doc_id, body_rev_id}}
    else
      _ -> {:error, :not_found}
    end
  end

  defp resolve_physical({type, id, rid}) when type in [:fact, :habit] do
    with {:ok, record} <- RevisionReads.record(type, id),
         {:ok, _header, snapshot} <- RevisionReads.exact(record, rid),
         %{document_id: doc_id, id: rev_id} <- snapshot.physical do
      {:ok, {doc_id, rev_id}}
    else
      _ -> {:error, :not_found}
    end
  end

  defp resolve_physical({book_id, item_id, rev_id}) do
    with {:ok, item} <- DraftBook.fetch_item(Repo, book_id, item_id),
         %DocumentRevision{content_document_id: doc_id, document_revision_id: phys_rev_id}
         when is_binary(doc_id) and is_binary(phys_rev_id) <-
           Repo.get_by(DocumentRevision, document_id: item.id, id: rev_id) do
      {:ok, {doc_id, phys_rev_id}}
    else
      _ -> {:error, :not_found}
    end
  end

  defp resolve_physical(_), do: {:error, :not_found}

  defp cast_uuid(value) when is_binary(value) and byte_size(value) == 36 do
    case UUIDv7.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :not_found}
    end
  end

  defp cast_uuid(_), do: {:error, :not_found}
end
