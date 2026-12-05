defmodule RintoPMO.AttachmentsTest do
  use RintoPMO.DataCase, async: true

  import ExUnit.CaptureLog

  alias RintoPMO.Attachments
  alias RintoPMO.Attachments.Storage
  alias RintoPMO.ImageFixtures

  setup do
    objects = start_supervised!({Agent, fn -> %{} end})

    Req.Test.stub(Storage, fn conn ->
      assert ["test-bucket", "attachments", id] = conn.path_info

      if conn.method == "DELETE" do
        assert ["AWS4-HMAC-SHA256 " <> _] = Plug.Conn.get_req_header(conn, "authorization")
      else
        assert Map.has_key?(URI.decode_query(conn.query_string), "X-Amz-Signature")
      end

      case conn.method do
        "PUT" ->
          {:ok, bytes, conn} = Plug.Conn.read_body(conn)
          Agent.update(objects, &Map.put(&1, id, bytes))
          Plug.Conn.send_resp(conn, 200, "")

        "GET" ->
          case Agent.get(objects, &Map.fetch(&1, id)) do
            {:ok, bytes} -> Plug.Conn.send_resp(conn, 200, bytes)
            :error -> Plug.Conn.send_resp(conn, 404, "")
          end

        "DELETE" ->
          Agent.update(objects, &Map.delete(&1, id))
          Plug.Conn.send_resp(conn, 204, "")
      end
    end)

    {:ok, actor: insert(:actor), objects: objects}
  end

  describe "create_attachment/1" do
    test "records what the bytes are, not what the request claimed", %{actor: actor} do
      bytes = ImageFixtures.png(640, 480)

      assert {:ok, attachment} =
               Attachments.create_attachment(%{
                 "actor_id" => actor.id,
                 "filename" => "screenshot.png",
                 "content" => bytes
               })

      assert attachment.mime_type == "image/png"
      assert attachment.width == 640
      assert attachment.height == 480
      assert attachment.byte_size == byte_size(bytes)
      assert attachment.filename == "screenshot.png"
    end

    test "sets and signs the MIME header identified from bytes, not the filename", %{actor: actor} do
      bytes = ImageFixtures.jpeg(10, 10)

      Req.Test.expect(Storage, fn conn ->
        assert conn.method == "PUT"
        assert Plug.Conn.get_req_header(conn, "content-type") == ["image/jpeg"]
        assert URI.decode_query(conn.query_string)["X-Amz-SignedHeaders"] == "content-type;host"
        assert {:ok, ^bytes, conn} = Plug.Conn.read_body(conn)
        Plug.Conn.send_resp(conn, 200, "")
      end)

      assert {:ok, attachment} =
               Attachments.create_attachment(%{
                 "actor_id" => actor.id,
                 "filename" => "definitely.png",
                 "content" => bytes
               })

      assert attachment.mime_type == "image/jpeg"
    end

    test "writes the bytes where the id says they are", %{actor: actor} do
      bytes = ImageFixtures.png()

      assert {:ok, attachment} =
               Attachments.create_attachment(%{"actor_id" => actor.id, "content" => bytes})

      assert {:ok, ^bytes} = Attachments.read_attachment(attachment)
    end

    test "accepts a file on disk, which is what an upload gives us", %{actor: actor} do
      path =
        Path.join(System.tmp_dir!(), "attachment-source-#{System.unique_integer([:positive])}")

      File.write!(path, ImageFixtures.gif(8, 8))
      on_exit(fn -> File.rm(path) end)

      assert {:ok, attachment} =
               Attachments.create_attachment(%{"actor_id" => actor.id, "path" => path})

      assert attachment.mime_type == "image/gif"
      assert attachment.width == 8
    end

    test "rejects a format no provider takes inline", %{actor: actor} do
      assert {:error, :unsupported_image, details} =
               Attachments.create_attachment(%{"actor_id" => actor.id, "content" => "%PDF-1.7"})

      assert "image/png" in details["supported"]
    end

    test "rejects bytes over the inline size cap", %{actor: actor} do
      oversize = ImageFixtures.png() <> :binary.copy("x", Attachments.max_bytes())

      assert {:error, :image_too_large, details} =
               Attachments.create_attachment(%{"actor_id" => actor.id, "content" => oversize})

      assert details["limit"] == Attachments.max_bytes()
    end

    test "rejects an image past the dimension cap", %{actor: actor} do
      too_wide = Attachments.max_dimension() + 1

      assert {:error, :image_too_large, details} =
               Attachments.create_attachment(%{
                 "actor_id" => actor.id,
                 "content" => ImageFixtures.png(too_wide, 10)
               })

      assert details["width"] == too_wide
    end

    test "leaves no bytes behind when the row is rejected", %{objects: objects} do
      bytes = ImageFixtures.png(1234, 567)

      assert {:error, changeset} =
               Attachments.create_attachment(%{"actor_id" => nil, "content" => bytes})

      assert %{actor_id: ["can't be blank"]} = errors_on(changeset)
      assert Agent.get(objects, &map_size/1) == 0
    end

    test "reports a missing source rather than storing an empty file", %{actor: actor} do
      assert {:error, :bad_request, _details} =
               Attachments.create_attachment(%{"actor_id" => actor.id})
    end
  end

  describe "delete_attachment/1" do
    test "keeps the row for retry on bucket, permission, service, and ambiguous 404 failures", %{
      actor: actor
    } do
      {:ok, attachment} =
        Attachments.create_attachment(%{actor_id: actor.id, content: ImageFixtures.png()})

      for {status, body} <- [
            {404, "<Error><Code>NoSuchBucket</Code><Message>body-marker</Message></Error>"},
            {404, "<html>body-marker <Error><Code>NoSuchKey</Code></Error></html>"},
            {404,
             "<Error><Code>NoSuchKey</Code><Code>NoSuchBucket</Code><Message>body-marker</Message></Error>"},
            {403, "<Error><Code>AccessDenied</Code><Message>body-marker</Message></Error>"}
          ] do
        Req.Test.expect(Storage, fn conn ->
          assert conn.method == "DELETE"
          Plug.Conn.send_resp(conn, status, body)
        end)

        log =
          capture_log(fn ->
            assert {:error, :attachment_undeletable, %{"reason" => "storage_failed"}} =
                     Attachments.delete_attachment(attachment)
          end)

        assert log =~ "operation=delete http_status=#{status}"
        refute log =~ "body-marker"
        refute log =~ "X-Amz-"
        refute log =~ "test-key"
        refute log =~ "test-secret"
        assert Attachments.get_attachment!(attachment.id).id == attachment.id
      end

      assert {:ok, _} = Attachments.delete_attachment(attachment)
      assert_raise Ecto.NoResultsError, fn -> Attachments.get_attachment!(attachment.id) end
    end

    @tag timeout: 10_000
    test "keeps the row when the SDK's transport errors exceed the delete deadline", %{
      actor: actor
    } do
      {:ok, attachment} =
        Attachments.create_attachment(%{actor_id: actor.id, content: ImageFixtures.png()})

      Req.Test.stub(Storage, fn conn ->
        assert conn.method == "DELETE"
        Req.Test.transport_error(conn, :timeout)
      end)

      log =
        capture_log(fn ->
          assert {:error, :attachment_undeletable, %{"reason" => "storage_unavailable"}} =
                   Attachments.delete_attachment(attachment)
        end)

      assert log =~ "operation=delete reason=timeout"
      refute log =~ "X-Amz-"
      refute log =~ "s3.example.test"
      assert Attachments.get_attachment!(attachment.id).id == attachment.id
    end

    test "commits deletion when S3 explicitly confirms that the key is already missing", %{
      actor: actor,
      objects: objects
    } do
      {:ok, attachment} =
        Attachments.create_attachment(%{actor_id: actor.id, content: ImageFixtures.png()})

      Agent.update(objects, &Map.delete(&1, attachment.id))

      Req.Test.expect(Storage, fn conn ->
        assert conn.method == "DELETE"

        Plug.Conn.send_resp(conn, 404, """
        <?xml version="1.0" encoding="UTF-8"?>
        <Error><Code>NoSuchKey</Code><Message>The specified key does not exist.</Message></Error>
        """)
      end)

      assert {:ok, _} = Attachments.delete_attachment(attachment)
      assert_raise Ecto.NoResultsError, fn -> Attachments.get_attachment!(attachment.id) end
    end

    test "removes the row and the bytes", %{actor: actor} do
      {:ok, attachment} =
        Attachments.create_attachment(%{"actor_id" => actor.id, "content" => ImageFixtures.png()})

      assert {:ok, _deleted} = Attachments.delete_attachment(attachment)
      assert {:error, :enoent} = Storage.read(attachment.id)

      assert_raise Ecto.NoResultsError, fn -> Attachments.get_attachment!(attachment.id) end
    end
  end
end
