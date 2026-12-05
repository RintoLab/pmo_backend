defmodule RintoPMOWeb.V1.ChatImageSendTest do
  use RintoPMOWeb.ConnCase, async: false

  alias RintoPMO.{Attachments, AttachmentsMock, ImageFixtures, Repo}
  alias RintoPMO.Attachments.{Attachment, Storage, Upload}
  alias RintoPMO.MulticaChat.Client

  @session "018cccc4-7abf-7000-8000-000000000075"
  @submission "018cccc4-7abf-7000-8000-000000000076"
  @message "018cccc4-7abf-7000-8000-000000000077"
  @task "018cccc4-7abf-7000-8000-000000000078"
  @messages "/api/chat/sessions/#{@session}/messages"
  @result %{"message_id" => @message, "task_id" => @task}

  setup {Req.Test, :verify_on_exit!}

  setup %{conn: conn} do
    old = Application.get_env(:rinto_pmo, Client)

    Application.put_env(:rinto_pmo, Client,
      origin: "https://multica.example.test",
      token: "mul_integration_test",
      workspace_id: @session,
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      if old,
        do: Application.put_env(:rinto_pmo, Client, old),
        else: Application.delete_env(:rinto_pmo, Client)
    end)

    stub(AttachmentsMock, :get_attachment!, &Attachments.get_attachment!/1)
    stub(AttachmentsMock, :read_attachment, &Attachments.read_attachment/1)

    {key, uri} = request_upload(conn)
    {:ok, key: key, uri: uri}
  end

  test "the checked image is readable before the send and reloads after the normal acknowledgement",
       ctx do
    png = ImageFixtures.png()
    staged_image(ctx.key, png)

    Req.Test.expect(__MODULE__, fn upstream ->
      assert_send(upstream, ctx.uri)
      assert_bound(ctx)
      upstream |> put_status(201) |> Req.Test.json(@result)
    end)

    assert ctx |> send_image() |> json_response(201) == %{"data" => @result}

    Req.Test.expect(Storage, fn object ->
      assert object.method == "GET"
      assert object.request_path == "/test-bucket/attachments/#{ctx.key}"
      send_resp(object, 200, png)
    end)

    preview = build_conn() |> authenticate() |> get(~p"/api/v1/attachments/#{ctx.key}/content")
    assert response(preview, 200) == png
    assert get_resp_header(preview, "content-type") == ["image/png; charset=utf-8"]
  end

  test "a local binding failure makes no Multica request and leaves no readable attachment",
       ctx do
    staged_image(ctx.key, ImageFixtures.png())

    Repo.query!(
      "ALTER TABLE attachments ADD CONSTRAINT test_refuse_chat_image CHECK (false) NOT VALID"
    )

    assert %{"error" => "chat_image_binding_unavailable"} =
             ctx |> send_image() |> json_response(503)

    assert {:error, :not_found} = Attachments.download_url(ctx.uri)
    assert Repo.get(Upload, ctx.key)
  end

  test "all images must bind, or none becomes readable and no message is sent", ctx do
    {other_key, other_uri} = request_upload(ctx.conn)
    staged_image(ctx.key, ImageFixtures.png())
    stub_staged_get(other_key, "not an image")

    request = %{
      content: "![one](reference#0) ![two](reference#1)",
      submission_id: @submission,
      refs: [%{type: "attachment", id: ctx.key}, %{type: "attachment", id: other_key}]
    }

    assert %{"error" => "chat_image_invalid"} =
             ctx.conn
             |> post(~p"/api/v1/chat/sessions/#{@session}/messages", request)
             |> json_response(422)

    for uri <- [ctx.uri, other_uri],
        do: assert({:error, :not_found} == Attachments.download_url(uri))
  end

  test "bind checks actual format and pixel dimensions, not the reported MIME", ctx do
    for bytes <- ["not a jpeg", ImageFixtures.png(8_001, 1)] do
      stub_staged_get(ctx.key, bytes)
      assert %{"error" => "chat_image_invalid"} = ctx |> send_image() |> json_response(422)
      assert {:error, :not_found} = Attachments.download_url(ctx.uri)
    end
  end

  test "an invalid submission ID does not bind or touch staging", ctx do
    assert %{"error" => "chat_invalid_request"} =
             ctx |> send_image("invalid") |> json_response(422)

    assert {:error, :not_found} = Attachments.download_url(ctx.uri)
  end

  test "a remote refusal leaves the image bound; an explicit retry reuses its ID", ctx do
    staged_image(ctx.key, ImageFixtures.png())

    Req.Test.expect(__MODULE__, fn upstream ->
      assert_send(upstream, ctx.uri)
      assert_bound(ctx)
      send_resp(upstream, 400, "rejected")
    end)

    assert %{"error" => "chat_rejected"} = ctx |> send_image() |> json_response(422)
    original = assert_bound(ctx)

    # No second staging read/write. This is an explicit existing chat retry,
    # not a resend triggered by attachment handling.
    Req.Test.expect(__MODULE__, fn upstream ->
      assert_send(upstream, ctx.uri)
      assert ^original = assert_bound(ctx)
      upstream |> put_status(201) |> Req.Test.json(@result)
    end)

    assert ctx |> send_image() |> json_response(201) == %{"data" => @result}
  end

  test "acceptance with a lost response preserves the image and uses normal chat history", ctx do
    staged_image(ctx.key, ImageFixtures.png())
    caller = self()

    Req.Test.expect(__MODULE__, fn upstream ->
      content = assert_send(upstream, ctx.uri)
      assert_bound(ctx)
      send(caller, {:upstream_saved, content})
      Req.Test.transport_error(upstream, :timeout)
    end)

    assert %{"error" => "chat_timeout"} = ctx |> send_image() |> json_response(504)
    assert_receive {:upstream_saved, content}
    assert_bound(ctx)

    Req.Test.expect(Storage, fn object ->
      assert object.method == "DELETE"
      assert object.request_path == "/test-bucket/attachment-uploads/#{ctx.key}"
      send_resp(object, 204, "")
    end)

    expires = Repo.get!(Upload, ctx.key).bind_expires_at
    assert :ok = Attachments.cleanup_expired(expires)
    refute Repo.get(Upload, ctx.key)
    assert_bound(ctx)

    Req.Test.expect(__MODULE__, fn upstream ->
      assert upstream.method == "GET"
      assert upstream.request_path == "#{@messages}/page"

      Req.Test.json(upstream, %{
        "messages" => [
          %{
            "id" => @message,
            "chat_session_id" => @session,
            "role" => "user",
            "content" => content
          }
        ],
        "has_more" => false
      })
    end)

    assert %{"data" => %{"messages" => [%{"id" => @message, "content" => ^content}]}} =
             ctx.conn |> get(~p"/api/v1/chat/sessions/#{@session}/messages") |> json_response(200)
  end

  defp request_upload(conn) do
    assert %{"data" => %{"res_key" => key, "uri" => uri}} =
             conn
             |> post(~p"/api/v1/chat/attachments/uploads", %{
               filename: "paste.jpg",
               content_type: "image/jpeg"
             })
             |> json_response(201)

    assert {:error, :not_found} = Attachments.download_url(uri)
    {key, uri}
  end

  defp stub_staged_get(key, bytes) do
    Req.Test.expect(Storage, fn upstream ->
      assert upstream.method == "GET"
      assert upstream.request_path == "/test-bucket/attachment-uploads/#{key}"
      send_resp(upstream, 200, bytes)
    end)
  end

  defp staged_image(key, bytes) do
    stub_staged_get(key, bytes)

    Req.Test.expect(Storage, fn upstream ->
      assert upstream.method == "PUT"
      assert upstream.request_path == "/test-bucket/attachments/#{key}"
      assert get_req_header(upstream, "content-type") == ["image/png"]
      assert {:ok, ^bytes, _} = read_body(upstream)
      send_resp(upstream, 200, "")
    end)
  end

  defp send_image(ctx, submission \\ @submission) do
    post(ctx.conn, ~p"/api/v1/chat/sessions/#{@session}/messages", %{
      content: "![paste](reference#0)",
      submission_id: submission,
      refs: [%{type: "attachment", id: ctx.key}]
    })
  end

  defp assert_send(upstream, uri) do
    assert upstream.method == "POST" and upstream.request_path == @messages
    assert {:ok, body, _} = read_body(upstream)
    content = "![paste](#{uri})"
    assert JSON.decode!(body) == %{"content" => content, "submission_id" => @submission}
    content
  end

  defp assert_bound(ctx) do
    assert %Attachment{mime_type: "image/png", width: 1, height: 1} =
             row = Repo.get!(Attachment, ctx.key)

    assert {:ok, _url, _ttl} = Attachments.download_url(ctx.uri)
    row
  end
end
