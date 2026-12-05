defmodule RintoPMO.Attachments.StorageCompatibilityTest do
  use RintoPMO.DataCase, async: false

  alias ExOss.Client
  alias ExOss.Storage, as: OSS
  alias RintoPMO.{Attachments, Documents, ImageFixtures}
  alias RintoPMO.Attachments.{Attachment, CleanupWorker, Storage, Upload}

  setup do
    original = Application.fetch_env!(:rinto_pmo, Storage)
    on_exit(fn -> Application.put_env(:rinto_pmo, Storage, original) end)
    Req.Test.verify_on_exit!()
    %{config: original}
  end

  test "legacy prefixes and split endpoints survive image IO; unsafe delete sends no request",
       ctx do
    configure(ctx,
      endpoint: "http://inside.example.test:19000/internal-prefix",
      download_endpoint: "https://outside.example.test/external-prefix",
      region: "us-west-2"
    )

    actor = insert(:actor)
    bytes = ImageFixtures.png()

    Req.Test.expect(Storage, fn conn ->
      assert conn.method == "PUT"
      assert conn.host == "inside.example.test"
      assert conn.port == 19_000
      assert ["internal-prefix", "test-bucket", "attachments", id] = conn.path_info
      assert request_params(conn)["X-Amz-Credential"] =~ "/us-west-2/s3/aws4_request"
      assert {:ok, ^bytes, conn} = Plug.Conn.read_body(conn)
      send(self(), {:written, id})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    assert {:ok, attachment} =
             Attachments.create_attachment(%{actor_id: actor.id, content: bytes})

    id = attachment.id
    assert_received {:written, ^id}

    Req.Test.expect(Storage, fn conn ->
      assert conn.method == "GET"
      assert conn.host == "inside.example.test"
      assert ["internal-prefix", "test-bucket", "attachments", ^id] = conn.path_info
      assert request_params(conn)["X-Amz-Signature"]
      Plug.Conn.send_resp(conn, 200, bytes)
    end)

    assert {:ok, ^bytes} = Attachments.read_attachment(attachment)
    assert {:ok, download, 300} = Attachments.download_url("rinto://attachment/#{id}")

    assert %URI{host: "outside.example.test", path: path, query: query} = URI.parse(download)
    assert path == "/external-prefix/test-bucket/attachments/#{id}"
    assert URI.decode_query(query)["response-content-type"] == "image/png"

    assert {:error, :attachment_undeletable,
            %{"reason" => "unsupported_capability", "capability" => "delete_with_endpoint_prefix"}} =
             Attachments.delete_attachment(attachment)

    assert Attachments.get_attachment!(id).id == id

    assert {:error, {:unsupported_capability, :copy_with_endpoint_prefix}} =
             Attachments.prepare_upload(%{actor_id: actor.id, content_type: "application/pdf"})

    assert Repo.aggregate(Upload, :count) == 0
  end

  test "a bucket ignoring signed Range cannot bind or expose the attachment" do
    actor = insert(:actor)
    project = insert(:project)

    upload =
      Repo.insert!(%Upload{
        id: UUIDv7.generate(),
        actor_id: actor.id,
        content_type: "application/pdf",
        extension: "pdf",
        bind_expires_at: DateTime.add(DateTime.utc_now(), 600)
      })

    key = upload.id <> ".pdf"
    uri = "rinto://attachment/#{key}"

    Req.Test.expect(Storage, fn conn ->
      assert conn.method == "GET"
      assert conn.path_info == ["test-bucket", "attachment-uploads", key]
      assert Plug.Conn.get_req_header(conn, "range") == ["bytes=0-0"]
      Plug.Conn.send_resp(conn, 200, "range ignored")
    end)

    assert {:error, :unresolvable_references,
            %{uris: [^uri], reason: {:unsupported_capability, :ranged_object_inspection}}} =
             Documents.create_document(%{
               actor_id: actor.id,
               project_id: project.id,
               title: "Pending upload on the locked SDK",
               markdown: "[file](#{uri})"
             })

    assert Repo.get(Upload, upload.id)
    refute Repo.get(Attachment, upload.id)
    assert {:error, :not_found} = Attachments.download_url(uri)
  end

  test "an explicit storage refusal reports unsupported conditional COPY" do
    key = UUIDv7.generate()

    Req.Test.expect(Storage, fn conn ->
      assert conn.method == "PUT"
      assert conn.path_info == ["test-bucket", "attachments", key]
      assert Plug.Conn.get_req_header(conn, "if-none-match") == ["*"]
      assert Plug.Conn.get_req_header(conn, "x-amz-copy-source-if-match") == [~s("source")]
      Plug.Conn.send_resp(conn, 405, "<Error><Code>MethodNotAllowed</Code></Error>")
    end)

    assert {:error, {:unsupported_capability, :conditional_copy}} =
             Storage.promote(key, %{size: 1, identity: ~s("source")})
  end

  test "virtual native bucket endpoints do not duplicate the bucket or treat HEAD as deletion",
       ctx do
    configure(ctx,
      provider: :aliyun,
      bucket_addressing: :virtual,
      endpoint_mode: :bucket,
      region: "cn-hangzhou",
      endpoint: "http://private-bucket.example.test:19001",
      download_endpoint: "https://public-bucket.example.test"
    )

    bytes = ImageFixtures.png()
    actor = insert(:actor)

    Req.Test.expect(Storage, fn conn ->
      assert conn.method == "PUT"
      assert conn.host == "private-bucket.example.test"
      assert ["attachments", _id] = conn.path_info
      assert request_params(conn)["x-oss-credential"] =~ "/cn-hangzhou/oss/aliyun_v4_request"
      assert {:ok, ^bytes, conn} = Plug.Conn.read_body(conn)
      Plug.Conn.send_resp(conn, 200, "")
    end)

    assert {:ok, attachment} =
             Attachments.create_attachment(%{actor_id: actor.id, content: bytes})

    id = attachment.id

    Req.Test.expect(Storage, fn conn ->
      assert conn.method == "GET"
      assert conn.host == "private-bucket.example.test"
      assert conn.path_info == ["attachments", id]
      Plug.Conn.send_resp(conn, 200, bytes)
    end)

    assert {:ok, ^bytes} = Attachments.read_attachment(attachment)
    assert {:ok, url, 300} = Attachments.download_url("rinto://attachment/#{id}")
    assert %URI{host: "public-bucket.example.test", path: path, query: query} = URI.parse(url)
    assert path == "/attachments/#{id}"
    assert URI.decode_query(query)["response-cache-control"] == "private, no-store"

    assert {:error, {:unsupported_capability, :s3_conditional_copy}} =
             Attachments.prepare_upload(%{actor_id: actor.id, content_type: "application/pdf"})

    assert Repo.aggregate(Upload, :count) == 0

    pending =
      Repo.insert!(%Upload{
        id: UUIDv7.generate(),
        actor_id: actor.id,
        content_type: "application/pdf",
        extension: "pdf",
        bind_expires_at: DateTime.add(DateTime.utc_now(), -1)
      })

    key = pending.id <> ".pdf"

    client =
      :rinto_pmo
      |> Application.fetch_env!(Storage)
      |> Client.new()

    for status <- [403, 404] do
      Req.Test.expect(Storage, fn conn ->
        assert conn.method == "HEAD"
        assert conn.host == "private-bucket.example.test"
        assert conn.path_info == ["attachment-uploads", key]
        Plug.Conn.send_resp(conn, status, "")
      end)

      assert {:error, :no_metadata} =
               OSS.metadata(client, "test-bucket", "attachment-uploads/#{key}")
    end

    for {status, body} <- [
          {403, "<Error><Code>AccessDenied</Code></Error>"},
          {404, "proxy 404"},
          {404, "<html><Code>NoSuchKey</Code></html>"}
        ] do
      expect_native_delete("attachment-uploads", key, status, body)
      assert {:error, {:attachment_cleanup_failed, 1}} = CleanupWorker.perform(%Oban.Job{})
      assert Repo.get(Upload, pending.id)
    end

    expect_native_delete("attachment-uploads", key, 204, "")
    expect_native_delete("attachments", key, 204, "")
    assert :ok = CleanupWorker.perform(%Oban.Job{})
    refute Repo.get(Upload, pending.id)
    assert :ok = CleanupWorker.perform(%Oban.Job{})
  end

  defp configure(ctx, overrides) do
    Application.put_env(:rinto_pmo, Storage, Keyword.merge(ctx.config, overrides))
  end

  defp expect_native_delete(prefix, key, status, body) do
    Req.Test.expect(Storage, fn conn ->
      assert conn.method == "DELETE"
      assert conn.host == "private-bucket.example.test"
      assert conn.path_info == [prefix, key]
      assert ["OSS4-HMAC-SHA256 " <> _] = Plug.Conn.get_req_header(conn, "authorization")
      Plug.Conn.send_resp(conn, status, body)
    end)
  end

  defp request_params(conn), do: URI.decode_query(conn.query_string)
end
