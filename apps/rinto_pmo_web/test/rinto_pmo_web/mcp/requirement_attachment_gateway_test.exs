defmodule RintoPMOWeb.MCP.RequirementAttachmentGatewayTest do
  use RintoPMOWeb.MCPHelpers, async: false

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.{Attachments, MCPCredentials, Repo}
  alias RintoPMO.Attachments.{Attachment, Key, Storage, Upload}
  alias RintoPMOWeb.MCP.Servers.All

  setup do
    old = Application.fetch_env(:rinto_pmo, :attachment_direct_upload)
    Application.put_env(:rinto_pmo, :attachment_direct_upload, RintoPMO.DirectUploadFixture)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:rinto_pmo, :attachment_direct_upload, value)
        :error -> Application.delete_env(:rinto_pmo, :attachment_direct_upload)
      end
    end)

    :ok
  end

  test "requirement reply attachment requires its exact location and an active original credential",
       c do
    bytes = "synthetic requirement reply attachment"

    {:ok, pending} =
      Attachments.prepare_upload(%{actor_id: c.current_actor.id, content_type: "text/plain"})

    copied = start_supervised!({Agent, fn -> false end})
    Req.Test.stub(Storage, &object(&1, pending.res_key, bytes, copied))

    target = publish_reply(pending.uri)
    id = Key.id(pending.res_key)
    assert Repo.get!(Attachment, id).is_dedicated
    refute Repo.get(Upload, id)

    assert refusal!(call(All, "attachment-get_download_url", %{"uri" => pending.uri})) =~
             "(not_found)"

    keys = [
      "tool:attachment_download_url",
      "tool:requirement-list_annotations",
      "resource_template:rinto://requirement/{id}"
    ]

    {:ok, credential, token} = issue(c.human_actor, c.current_actor.id, keys)
    {:ok, _, other} = issue(c.human_actor, c.current_actor.id, keys)

    for wrong <- [
          Map.delete(target, "reply_id"),
          Map.drop(target, ~w(annotation_id reply_id)),
          Map.put(target, "id", UUIDv7.generate())
        ] do
      assert refusal!(
               call(
                 All,
                 "attachment-get_download_url",
                 %{"uri" => pending.uri, "target" => wrong},
                 input(token)
               )
             ) =~ "(not_found)"
    end

    assert {:ok, %{"requires_auth" => true, "url" => url}} =
             call(
               All,
               "attachment-get_download_url",
               %{"uri" => pending.uri, "target" => target},
               input(token)
             )

    path = URI.parse(url).path
    assert String.starts_with?(path, "/mcp/attachment-download/")
    refute String.contains?(url, token)
    assert response(get(build_conn(), path), 401)
    assert response(download(other, path), 404)
    assert response(download(token, path), 200) == bytes
    assert get_resp_header(download(token, path), "cache-control") == ["no-store"]

    assert response(
             get(authenticate(build_conn()), legacy_reply_path(target, pending.res_key)),
             404
           )

    %{"content_document_id" => doc_id, "document_revision_id" => doc_rev_id} =
      authenticate(build_conn())
      |> get("/api/v1/requirements/#{target["id"]}")
      |> json_response(200)
      |> Map.fetch!("data")

    assert response(
             get(
               authenticate(build_conn()),
               unified_reply_path(doc_id, doc_rev_id, target, pending.res_key)
             ),
             200
           ) == bytes

    assert :ok = MCPCredentials.revoke(c.human_actor, credential.id)
    assert response(download(token, path), 401)
    assert response(download(other, path), 404)
  end

  defp publish_reply(uri) do
    assert {:ok, %{"id" => id, "body_revision_id" => rev}} =
             call(All, "requirement-create", %{"title" => "Attachment fixture"})

    args = %{"id" => id, "body_revision_id" => rev, "content" => "Root note"}

    assert {:ok, %{annotation_id: root}} = call(All, "requirement-create_annotation", args)

    assert {:ok, %{reply_id: reply}} =
             call(
               All,
               "requirement-reply_annotation",
               Map.merge(args, %{
                 "annotation_id" => root,
                 "content" => "[Synthetic attachment](#{uri})"
               })
             )

    %{
      "source" => "requirement_body",
      "id" => id,
      "body_revision_id" => rev,
      "annotation_id" => root,
      "reply_id" => reply
    }
  end

  defp legacy_reply_path(target, key) do
    %{"id" => id, "body_revision_id" => rev, "annotation_id" => root, "reply_id" => reply} =
      target

    "/api/v1/requirements/#{id}/body/revisions/#{rev}/annotations/#{root}/replies/#{reply}/attachments/#{key}/content"
  end

  defp unified_reply_path(doc_id, rev, %{"annotation_id" => root, "reply_id" => reply}, key) do
    "/api/v1/documents/#{doc_id}/revisions/#{rev}/annotations/#{root}/replies/#{reply}/attachments/#{key}/content"
  end

  defp object(conn, key, bytes, copied) do
    assert List.last(conn.path_info) == key

    case {conn.method, Enum.at(conn.path_info, -2)} do
      {"HEAD", "attachment-uploads"} ->
        metadata(conn, bytes, "text/plain")

      {"PUT", "attachments"} ->
        Agent.update(copied, fn _ -> true end)
        Plug.Conn.send_resp(conn, 200, "")

      {"HEAD", "attachments"} ->
        assert Agent.get(copied, & &1)

        conn
        |> put_resp_header("x-fixture-source", "fixture")
        |> metadata(bytes, "application/octet-stream")

      {"GET", "attachments"} ->
        assert Agent.get(copied, & &1)
        Plug.Conn.send_resp(conn, 200, bytes)
    end
  end

  defp metadata(conn, bytes, type) do
    conn
    |> put_resp_header("content-length", Integer.to_string(byte_size(bytes)))
    |> put_resp_header("content-type", type)
    |> put_resp_header("etag", "fixture")
    |> Plug.Conn.send_resp(200, "")
  end

  defp input(token), do: %{"authorization" => "Bearer " <> token}

  defp download(token, path),
    do: build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get(path)
end
