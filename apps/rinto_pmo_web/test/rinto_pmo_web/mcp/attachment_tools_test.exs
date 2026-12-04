defmodule RintoPMOWeb.MCP.AttachmentToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.{Attachments, AttachmentsMock, ImageFixtures, Repo}
  alias RintoPMO.Attachments.{Attachment, Storage}
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  test "uploads the exact validated bytes as the MCP actor and exchanges the durable reference",
       %{
         current_actor: actor
       } do
    bytes = ImageFixtures.png(12, 24)
    tester = self()
    expect(AttachmentsMock, :create_attachment, &Attachments.create_attachment/1)

    Req.Test.expect(Storage, fn conn ->
      assert conn.method == "PUT"
      assert conn.host == "s3.example.test"
      assert ["test-bucket", "attachments", id] = conn.path_info
      assert {:ok, ^bytes, conn} = Plug.Conn.read_body(conn)
      send(tester, {:stored, id})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    assert {:ok, %{uri: uri, attachment: row}} =
             call(All, "attachment_upload", %{
               "content_base64" => Base.encode64(bytes),
               "filename" => "design.png"
             })

    assert_received {:stored, id}
    assert uri == "rinto://attachment/#{id}"
    assert row["id"] == id
    assert row["actor_id"] == actor.id
    assert row["filename"] == "design.png"
    assert row["mime_type"] == "image/png"
    assert row["width"] == 12
    assert row["height"] == 24
    assert row["byte_size"] == byte_size(bytes)

    expect(AttachmentsMock, :get_attachment!, &Attachments.get_attachment!/1)
    expect(AttachmentsMock, :download_url, &Attachments.download_url/1)

    assert {:ok, %{url: url, expires_in: 300}} =
             call(All, "attachment_download_url", %{"uri" => uri})

    assert %URI{
             scheme: "https",
             host: "download.example.test",
             path: "/test-bucket/attachments/" <> ^id,
             query: query
           } = URI.parse(url)

    assert %{
             "X-Amz-Expires" => "300",
             "X-Amz-Signature" => signature,
             "response-cache-control" => "private, no-store",
             "response-content-disposition" => "attachment",
             "response-content-type" => "image/png"
           } = URI.decode_query(query)

    assert signature =~ ~r/\A[0-9a-f]{64}\z/
  end

  test "rejects malformed base64, oversize encoded content, and non-images without storing a row" do
    assert upload_refusal("!not base64!") =~ "(bad_request)"

    # 20,000,001 bytes still have the same padded Base64 length as the limit.
    oversize = :binary.copy("x", Attachments.max_bytes() + 2)
    assert upload_refusal(Base.encode64(oversize)) =~ "(image_too_large)"

    expect(AttachmentsMock, :create_attachment, &Attachments.create_attachment/1)
    assert upload_refusal(Base.encode64("not an image")) =~ "(unsupported_image)"
    assert Repo.aggregate(Attachment, :count) == 0
  end

  test "does not return a reference if S3 refuses the upload" do
    expect(AttachmentsMock, :create_attachment, &Attachments.create_attachment/1)

    Req.Test.expect(Storage, fn conn -> Plug.Conn.send_resp(conn, 503, "unavailable") end)

    assert upload_refusal(Base.encode64(ImageFixtures.png())) =~ "(attachment_unwritable)"
    assert Repo.aggregate(Attachment, :count) == 0
  end

  test "only accepts attachment reference URIs and refuses to sign for a missing row" do
    id = UUIDv7.generate()

    for uri <- ["https://example.test/#{id}", "rinto://doc/#{id}", "rinto://attachment/nope"] do
      assert refusal!(call(All, "attachment_download_url", %{"uri" => uri})) =~ "(bad_request)"
    end

    expect(AttachmentsMock, :get_attachment!, &Attachments.get_attachment!/1)

    assert refusal!(call(All, "attachment_download_url", %{"uri" => "rinto://attachment/#{id}"})) =~
             "(not_found)"
  end

  defp upload_refusal(base64) do
    refusal!(call(All, "attachment_upload", %{"content_base64" => base64}))
  end
end
