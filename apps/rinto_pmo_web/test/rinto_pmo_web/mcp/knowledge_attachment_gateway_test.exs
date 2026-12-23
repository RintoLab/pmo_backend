defmodule RintoPMOWeb.MCP.KnowledgeAttachmentGatewayTest do
  use RintoPMOWeb.MCPHelpers,
    async: false,
    parameterize: [%{type: "fact"}, %{type: "habit"}]

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.{Attachments, MCPCredentials, Repo}
  alias RintoPMO.Attachments.{Attachment, Key, Storage}
  alias RintoPMO.MCPCredentials.Credential
  alias RintoPMOWeb.Endpoint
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
  end

  test "exact knowledge body, root and reply tickets recheck the original credential on retrieval",
       c do
    Req.Test.set_req_test_to_shared()
    origin = start_http()
    uploads = create_uploads(c.current_actor.id)
    {body, root, reply} = write_locations(c.type, uploads)
    read = "resource_template:rinto://#{c.type}/{id}"
    discussion = "tool:#{c.type}-list_annotations"
    download = "tool:attachment_download_url"
    other_type = if c.type == "fact", do: "habit", else: "fact"
    keys = [read, discussion, download, "resource_template:rinto://#{other_type}/{id}"]
    {:ok, credential, token} = issue(c.human_actor, c.current_actor.id, keys)
    {:ok, _, other} = issue(c.human_actor, c.current_actor.id, keys)

    [body_path, root_path, reply_path] =
      for {target, upload} <- Enum.zip([body, root, reply], uploads) do
        assert Repo.get!(Attachment, Key.id(upload.res_key)).is_dedicated

        assert refusal!(
                 call(All, "attachment-get_download_url", %{"uri" => upload.uri}, input(token))
               ) =~ "(not_found)"

        assert %{
                 status: 200,
                 body: %{
                   "result" => %{
                     "structuredContent" => %{
                       "url" => url,
                       "requires_auth" => true,
                       "expires_in" => 300
                     }
                   }
                 }
               } =
                 live_ticket(origin, token, target, upload.uri)

        path = URI.parse(url).path
        assert String.starts_with?(path, "/mcp/attachment-download/")
        refute url =~ token
        refute url =~ upload.res_key
        assert response(get(build_conn(), path), 401)
        assert response(fetch(other, path), 404)
        response = live_fetch(origin, token, path)
        assert %{status: 200, body: bytes} = response
        assert bytes == upload.bytes
        assert Req.Response.get_header(response, "cache-control") == ["no-store"]
        assert Req.Response.get_header(response, "x-content-type-options") == ["nosniff"]
        path
      end

    [_body_upload, root_upload, reply_upload] = uploads
    assert refusal!(ticket(token, body, root_upload.uri)) =~ "(not_found)"
    assert refusal!(ticket(token, root, reply_upload.uri)) =~ "(not_found)"

    assert refusal!(ticket(token, Map.put(body, "source", other_type), hd(uploads).uri)) =~
             "(not_found)"

    assert refusal!(
             ticket(token, Map.put(body, "revision_id", UUIDv7.generate()), hd(uploads).uri)
           ) =~ "(not_found)"

    assert refusal!(
             ticket(token, Map.put(reply, "reply_id", UUIDv7.generate()), reply_upload.uri)
           ) =~ "(not_found)"

    set_keys(credential.id, keys -- [discussion])
    assert response(fetch(token, body_path), 200) == hd(uploads).bytes
    assert response(fetch(token, root_path), 403)
    assert response(fetch(token, reply_path), 403)

    set_keys(credential.id, keys -- [read])
    assert response(fetch(token, body_path), 403)
    assert response(fetch(token, reply_path), 403)

    set_keys(credential.id, keys -- [download])
    assert response(fetch(token, body_path), 403)
    assert response(fetch(token, reply_path), 403)
    assert :ok = MCPCredentials.revoke(c.human_actor, credential.id)
    assert %{status: 401} = live_fetch(origin, token, body_path)
    assert %{status: 404} = live_fetch(origin, other, reply_path)
  end

  defp start_http do
    http = Keyword.merge(Endpoint.config(:http), ip: {127, 0, 0, 1}, port: 0, startup_log: false)
    [spec] = Bandit.PhoenixAdapter.child_specs(Endpoint, otp_app: :rinto_pmo_web, http: http)
    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(start_supervised!(spec))
    "http://localhost:#{port}"
  end

  defp live_ticket(origin, token, target, uri) do
    version = "2026-07-28"
    tool = "attachment-get_download_url"

    Req.post!(origin <> "/mcp",
      auth: {:bearer, token},
      retry: false,
      headers: [
        {"accept", "application/json, text/event-stream"},
        {"mcp-protocol-version", version},
        {"mcp-name", tool},
        {"mcp-method", "tools/call"}
      ],
      json: %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{
          name: tool,
          arguments: %{uri: uri, target: target},
          _meta: %{
            "io.modelcontextprotocol/protocolVersion" => version,
            "io.modelcontextprotocol/clientCapabilities" => %{}
          }
        }
      }
    )
  end

  defp live_fetch(origin, token, path),
    do: Req.get!(origin <> path, auth: {:bearer, token}, retry: false)

  defp ticket(token, target, uri),
    do:
      call(All, "attachment-get_download_url", %{"uri" => uri, "target" => target}, input(token))

  defp fetch(token, path),
    do: build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get(path)

  defp input(token), do: %{"authorization" => "Bearer " <> token}

  defp set_keys(id, keys) do
    Repo.get!(Credential, id) |> Ecto.Changeset.change(capability_keys: keys) |> Repo.update!()
  end

  defp create_uploads(actor_id) do
    uploads =
      for place <- ~w(body root reply) do
        assert {:ok, upload} =
                 Attachments.prepare_upload(%{actor_id: actor_id, content_type: "text/plain"})

        Map.merge(upload, %{
          bytes: "Synthetic knowledge #{place} bytes",
          link: "[File](#{upload.uri})"
        })
      end

    stored = Map.new(uploads, &{&1.res_key, &1.bytes})
    Req.Test.stub(Storage, &object(&1, stored))
    uploads
  end

  defp write_locations(type, [body, root, reply]) do
    assert {:ok, %{"id" => id, "revision_id" => rid}} =
             call(All, "#{type}-register", %{
               "title" => "Attachments",
               "markdown" => body.link,
               "request_id" => "paper"
             })

    location = %{"id" => id, "revision_id" => rid}

    assert {:ok, %{annotation_id: aid}} =
             call(All, "#{type}-create_annotation", Map.put(location, "content", root.link))

    root_location = Map.put(location, "annotation_id", aid)

    assert {:ok, %{reply_id: reply_id}} =
             call(All, "#{type}-reply_annotation", Map.put(root_location, "content", reply.link))

    {Map.put(location, "source", type), Map.put(root_location, "source", type),
     root_location |> Map.put("source", type) |> Map.put("reply_id", reply_id)}
  end

  defp object(conn, stored) do
    bytes = Map.fetch!(stored, List.last(conn.path_info))

    case {conn.method, Enum.at(conn.path_info, -2)} do
      {"HEAD", "attachment-uploads"} ->
        metadata(conn, bytes, "text/plain")

      {"PUT", "attachments"} ->
        Plug.Conn.send_resp(conn, 200, "")

      {"HEAD", "attachments"} ->
        conn
        |> put_resp_header("x-fixture-source", "fixture")
        |> metadata(bytes, "application/octet-stream")

      {"GET", "attachments"} ->
        Plug.Conn.send_resp(conn, 200, bytes)
    end
  end

  defp metadata(conn, bytes, type) do
    conn
    |> put_resp_header("content-type", type)
    |> put_resp_header("content-length", Integer.to_string(byte_size(bytes)))
    |> put_resp_header("etag", "fixture")
    |> Plug.Conn.send_resp(200, "")
  end
end
