defmodule RintoPMOWeb.V1.ChatImageUploadTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.{Attachments, Repo}
  alias RintoPMO.Attachments.{Attachment, Upload}

  test "authentication is mandatory and an invalid filename does not leave an application",
       %{conn: conn} do
    assert %{"error" => "unauthorized"} =
             build_conn() |> post(~p"/api/v1/chat/attachments/uploads", %{}) |> json_response(401)

    assert %{"error" => "validation_error", "details" => %{"filename" => [_]}} =
             conn
             |> post(~p"/api/v1/chat/attachments/uploads", %{filename: String.duplicate("x", 256)})
             |> json_response(422)

    assert Repo.aggregate(Upload, :count) == 0
  end

  test "registers an unreadable chat application and returns a caller-facing PUT grant",
       %{conn: conn, current_actor: actor} do
    conn =
      post(conn, ~p"/api/v1/chat/attachments/uploads", %{
        filename: "paste.png",
        content_type: "Image/JPEG"
      })

    assert %{
             "data" => %{
               "res_key" => key,
               "uri" => uri,
               "upload" => %{"method" => "PUT", "url" => url, "headers" => headers},
               "upload_expires_at" => upload_expires_at,
               "bind_expires_at" => bind_expires_at
             }
           } = json_response(conn, 201)

    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert uri == "rinto://attachment/#{key}"
    assert headers == %{"content-type" => "image/jpeg"}
    assert %{host: "download.example.test", path: path, query: query} = URI.parse(url)
    assert path == "/test-bucket/attachment-uploads/#{key}"
    assert URI.decode_query(query)["X-Amz-SignedHeaders"] == "content-type;host"

    assert %Upload{
             actor_id: actor_id,
             filename: "paste.png",
             content_type: "Image/JPEG",
             purpose: :chat_image,
             extension: nil,
             bind_expires_at: deadline
           } = Repo.get!(Upload, key)

    assert actor_id == actor.id
    assert DateTime.to_iso8601(deadline) == bind_expires_at
    assert {:ok, put_deadline, 0} = DateTime.from_iso8601(upload_expires_at)
    assert DateTime.compare(put_deadline, DateTime.utc_now()) == :gt
    assert DateTime.compare(put_deadline, deadline) in [:lt, :eq]
    refute Repo.get(Attachment, key)
    assert {:error, :not_found} = Attachments.download_url(uri)

    assert {:error, {:unresolvable_references, %{reason: :attachment_not_found, uris: [^uri]}}} =
             Repo.transact(fn repo -> Attachments.bind_references(repo, ["![paste](#{uri})"]) end)

    assert %Upload{purpose: :chat_image} = Repo.get!(Upload, key)
  end

  test "signs opaque staging content when type is absent or not an inline image", %{conn: conn} do
    for params <- [%{}, %{content_type: "image/svg+xml"}] do
      assert %{
               "data" => %{
                 "res_key" => key,
                 "upload" => %{"headers" => %{"content-type" => "application/octet-stream"}}
               }
             } = conn |> post(~p"/api/v1/chat/attachments/uploads", params) |> json_response(201)

      assert %Upload{purpose: :chat_image, extension: nil} = Repo.get!(Upload, key)
    end
  end

  test "refuses a malformed content type before registering an upload", %{conn: conn} do
    assert %{"error" => "validation_error", "details" => %{"content_type" => [_]}} =
             conn
             |> post(~p"/api/v1/chat/attachments/uploads", %{
               content_type: "image/png\r\nx-example: value"
             })
             |> json_response(422)

    assert Repo.aggregate(Upload, :count) == 0
  end
end
