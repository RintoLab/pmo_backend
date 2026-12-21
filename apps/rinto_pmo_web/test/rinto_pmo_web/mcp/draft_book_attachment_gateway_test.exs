defmodule RintoPMOWeb.MCP.DraftBookAttachmentGatewayTest do
  use RintoPMOWeb.MCPHelpers, async: false

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.{Attachments, MCPCredentials, Repo, Reviews}
  alias RintoPMO.Attachments.{Attachment, ChatImages, Key, Storage, Upload}
  alias RintoPMOWeb.MCP.Servers.All

  setup do
    old = Application.get_env(:rinto_pmo, :attachment_direct_upload)
    Application.put_env(:rinto_pmo, :attachment_direct_upload, RintoPMO.DirectUploadFixture)

    on_exit(fn ->
      if old,
        do: Application.put_env(:rinto_pmo, :attachment_direct_upload, old),
        else: Application.delete_env(:rinto_pmo, :attachment_direct_upload)
    end)

    :ok
  end

  test "dedicated promotion never gives a naked URL; the exact position and original credential are required",
       c do
    bytes = "synthetic attachment"
    copy = start_supervised!({Agent, fn -> false end})

    {:ok, pending} =
      Attachments.prepare_upload(%{actor_id: c.current_actor.id, content_type: "text/plain"})

    key = pending.res_key
    Req.Test.stub(Storage, &object(&1, key, bytes, copy))
    {:ok, book} = Reviews.create_review(%{title: "Draft-book attachment fixtures"})
    book_locator = %{"draft_book_id" => book.id}

    assert {:ok, %{"id" => item, "version" => 1}} =
             call(
               All,
               "draft_book-document_create",
               Map.merge(book_locator, %{
                 "title" => "Attachment",
                 "markdown" => "[file](#{pending.uri})"
               })
             )

    assert Repo.get!(Attachment, Key.id(key)).is_dedicated
    refute Repo.get(Upload, Key.id(key))

    assert {:ok, %{"revision_id" => rev}} =
             call(All, "draft_book-show_document", Map.put(book_locator, "document_id", item))

    assert refusal!(call(All, "attachment-get_download_url", %{"uri" => pending.uri})) =~
             "(not_found)"

    keys = ~w(tool:attachment_download_url tool:draft_book-show_document)
    {:ok, credential, token} = issue(c.human_actor, c.current_actor.id, keys)
    {:ok, _, other} = issue(c.human_actor, c.current_actor.id, keys)

    location =
      Map.merge(book_locator, %{
        "source" => "draft_book_item",
        "document_id" => item,
        "revision_id" => rev
      })

    args = %{"uri" => pending.uri, "target" => location}

    assert {:ok, %{"requires_auth" => true, "url" => url}} =
             call(All, "attachment-get_download_url", args, input(token))

    path = URI.parse(url).path
    assert String.starts_with?(path, "/mcp/attachment-download/")
    refute String.contains?(url, token)
    assert response(get(build_conn(), path), 401)
    assert response(fetch(other, path), 404)
    permitted = fetch(token, path)
    assert response(permitted, 200) == bytes
    assert get_resp_header(permitted, "cache-control") == ["no-store"]

    assert :ok = MCPCredentials.revoke(c.human_actor, credential.id)
    assert response(fetch(token, path), 401)
  end

  test "a sent chat image cannot be rebound into a draft by its own uploader", c do
    {:ok, upload} =
      Attachments.prepare_chat_image_upload(c.current_actor.id, "sample.png", "image/png")

    Req.Test.stub(Storage, fn conn ->
      case conn.method do
        "GET" -> Plug.Conn.send_resp(conn, 200, RintoPMO.ImageFixtures.png())
        "PUT" -> Plug.Conn.send_resp(conn, 200, "")
      end
    end)

    link = "![image](#{upload.uri})"
    assert :ok = ChatImages.bind_for_send(c.current_actor.id, link)
    id = Key.id(upload.res_key)
    assert %{is_dedicated: false, provenance: :chat_image} = Repo.get!(Attachment, id)
    # Provenance must outlive the staging record removed by upload cleanup.
    Repo.delete!(Repo.get!(Upload, id))

    {:ok, book} = Reviews.create_review(%{title: "Synthetic chat source"})
    args = %{"draft_book_id" => book.id, "title" => "Draft"}

    assert refusal!(call(All, "draft_book-document_create", Map.put(args, "markdown", link))) =~
             "(validation_error)"

    assert Reviews.list_documents(book.id) == []

    assert {:ok, %{"id" => item}} = call(All, "draft_book-document_create", args)

    assert {:ok, %{"revision_id" => revision}} =
             call(All, "draft_book-show_document", %{
               "draft_book_id" => book.id,
               "document_id" => item
             })

    target = %{
      "draft_book_id" => book.id,
      "document_id" => item,
      "revision_id" => revision,
      "content" => link
    }

    assert refusal!(call(All, "draft_book-create_annotation", target)) =~ "(validation_error)"

    assert {:ok, %{"annotations" => []}} =
             call(All, "draft_book-list_annotations", Map.delete(target, "content"))
  end

  defp fetch(token, path),
    do: build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get(path)

  defp input(token), do: %{"authorization" => "Bearer " <> token}

  defp object(conn, key, bytes, copy) do
    prefix = conn.path_info |> Enum.at(-2)
    assert List.last(conn.path_info) == key

    case {conn.method, prefix} do
      {"HEAD", "attachment-uploads"} ->
        meta(conn, bytes, "text/plain")

      {"PUT", "attachments"} ->
        Agent.update(copy, fn _ -> true end)
        Plug.Conn.send_resp(conn, 200, "")

      {"HEAD", "attachments"} ->
        assert Agent.get(copy, & &1)

        conn
        |> Plug.Conn.put_resp_header("x-fixture-source", "fixture")
        |> meta(bytes, "application/octet-stream")

      {"GET", "attachments"} ->
        assert Agent.get(copy, & &1)
        Plug.Conn.send_resp(conn, 200, bytes)
    end
  end

  defp meta(conn, bytes, type) do
    conn
    |> Plug.Conn.put_resp_header("content-length", Integer.to_string(byte_size(bytes)))
    |> Plug.Conn.put_resp_header("content-type", type)
    |> Plug.Conn.put_resp_header("etag", "fixture")
    |> Plug.Conn.send_resp(200, "")
  end
end
