defmodule RintoPMOWeb.V1.ChatImageSendTest do
  use RintoPMOWeb.ConnCase, async: false
  use Oban.Testing, repo: RintoPMO.Repo

  alias RintoPMO.{Attachments, AttachmentsMock, ImageFixtures, Repo}
  alias RintoPMO.Attachments.{Attachment, Storage, Upload}
  alias RintoPMO.MulticaChat.{Client, ImageRecoveryWorker, ImageSubmission}

  @session "018cccc4-7abf-7000-8000-000000000075"
  @submission "018cccc4-7abf-7000-8000-000000000076"
  @message "018cccc4-7abf-7000-8000-000000000077"
  @task "018cccc4-7abf-7000-8000-000000000078"
  @messages "/api/chat/sessions/#{@session}/messages"
  @receipt "/api/chat/sessions/#{@session}/submissions/#{@submission}"

  setup {Req.Test, :verify_on_exit!}

  setup %{conn: conn} do
    old = Application.get_env(:rinto_pmo, Client)

    Application.put_env(:rinto_pmo, Client,
      origin: "https://multica.example.test",
      token: "mul_integration_test",
      workspace_id: @session,
      submission_receipts: true,
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      if old,
        do: Application.put_env(:rinto_pmo, Client, old),
        else: Application.delete_env(:rinto_pmo, Client)
    end)

    stub(AttachmentsMock, :get_attachment!, &Attachments.get_attachment!/1)
    stub(AttachmentsMock, :read_attachment, &Attachments.read_attachment/1)

    assert %{"data" => %{"res_key" => key, "uri" => uri}} =
             conn
             |> post(~p"/api/v1/chat/attachments/uploads", %{
               filename: "paste.jpg",
               content_type: "image/jpeg"
             })
             |> json_response(201)

    {:ok, key: key, uri: uri, body: "![paste](reference#0)"}
  end

  test "a lost response is reconciled by original receipt only, and a miss cannot release it",
       ctx do
    png = ImageFixtures.png()
    prepare_storage(ctx.key, png)

    Req.Test.expect(__MODULE__, fn upstream ->
      assert_send(upstream, ctx.uri)
      assert %ImageSubmission{state: :pending} = Repo.get!(ImageSubmission, @submission)

      assert %Upload{chat_submission_id: @submission, chat_bound: false} =
               Repo.get!(Upload, ctx.key)

      refute Repo.get(Attachment, ctx.key)
      Req.Test.transport_error(upstream, :timeout)
    end)

    assert %{
             "data" => %{
               "status" => "pending_confirmation",
               "attachment_status" => "processing",
               "submission_id" => @submission
             }
           } = ctx |> send_image() |> json_response(202)

    assert_enqueued(worker: ImageRecoveryWorker, args: %{"id" => @submission})

    assert %{"error" => "attachment_processing"} =
             ctx.conn |> get(~p"/api/v1/attachments/#{ctx.key}/content") |> json_response(409)

    assert {:error, :not_found} = Attachments.download_url(ctx.uri)

    Req.Test.expect(__MODULE__, fn upstream ->
      assert_receipt_request(upstream)
      send_resp(upstream, 404, "")
    end)

    assert {:snooze, 30} = recover()
    assert :ok = Attachments.cleanup_expired(DateTime.add(DateTime.utc_now(), 172_800, :second))
    assert %Upload{chat_submission_id: @submission} = Repo.get!(Upload, ctx.key)
    assert %{"data" => %{"status" => "pending_confirmation"}} = status(ctx)
    assert response(send_image(ctx), 202)

    assert %{"error" => "chat_conflict"} =
             ctx
             |> Map.put(:body, "different ![paste](reference#0)")
             |> send_image()
             |> json_response(409)

    Req.Test.expect(__MODULE__, fn upstream ->
      assert_receipt_request(upstream)
      Req.Test.json(upstream, Map.put(lookup_receipt(ctx.uri), "content_sha256", "other payload"))
    end)

    assert {:snooze, 30} = recover()
    assert {:error, :not_found} = Attachments.download_url(ctx.uri)

    Req.Test.expect(__MODULE__, fn upstream ->
      assert_receipt_request(upstream)
      Req.Test.json(upstream, lookup_receipt(ctx.uri))
    end)

    assert :ok = recover()
    assert :ok = recover()

    assert %{
             "data" => %{
               "status" => "saved",
               "message_id" => @message,
               "attachment_status" => "ready"
             }
           } = status(ctx)

    assert %Attachment{mime_type: "image/png", width: 1, height: 1} =
             Repo.get!(Attachment, ctx.key)

    assert {:ok, _url, _ttl} = Attachments.download_url(ctx.uri)

    Req.Test.expect(Storage, fn object ->
      assert object.method == "GET" and
               object.request_path == "/test-bucket/attachments/#{ctx.key}"

      send_resp(object, 200, png)
    end)

    assert ctx.conn |> get(~p"/api/v1/attachments/#{ctx.key}/content") |> response(200) == png
  end

  test "a fresh worker binds a recorded acknowledgement after a real local DB failure", ctx do
    prepare_storage(ctx.key, ImageFixtures.png())

    # NOT VALID skips old rows, but PostgreSQL still enforces it for the
    # image insert in this test. The SQL Sandbox rolls the DDL back.
    Repo.query!(
      "ALTER TABLE attachments ADD CONSTRAINT test_refuse_chat_image CHECK (false) NOT VALID"
    )

    Req.Test.expect(__MODULE__, fn upstream ->
      assert_send(upstream, ctx.uri)
      upstream |> put_status(201) |> Req.Test.json(receipt())
    end)

    assert %{
             "data" => %{
               "status" => "saved",
               "message_id" => @message,
               "attachment_status" => "processing"
             }
           } =
             ctx |> send_image() |> json_response(201)

    assert %ImageSubmission{state: :accepted, receipt: %{"message_id" => @message}} =
             Repo.get!(ImageSubmission, @submission)

    assert {:error, :not_found} = Attachments.download_url(ctx.uri)
    assert :ok = Attachments.cleanup_expired(DateTime.add(DateTime.utc_now(), 172_800, :second))
    assert Repo.get(Upload, ctx.key)

    Repo.query!("ALTER TABLE attachments DROP CONSTRAINT test_refuse_chat_image")

    # Only persisted job args, acceptance and image metadata are needed;
    # no process-local response and no upstream request are available here.
    assert :ok = Task.await(Task.async(&recover/0))
    assert :ok = recover()
    assert %{"data" => %{"message_id" => @message, "attachment_status" => "ready"}} = status(ctx)
    assert %{"data" => %{"message_id" => @message}} = ctx |> send_image() |> json_response(201)
  end

  test "a definitive remote refusal releases the reservation without binding", ctx do
    prepare_storage(ctx.key, ImageFixtures.png())

    Req.Test.expect(__MODULE__, fn upstream ->
      assert_send(upstream, ctx.uri)
      send_resp(upstream, 400, "rejected")
    end)

    assert %{"error" => "chat_rejected"} = ctx |> send_image() |> json_response(422)
    assert %{"data" => %{"status" => "rejected"}} = status(ctx)

    assert %Upload{chat_submission_id: nil, chat_snapshot: nil, chat_bound: false} =
             Repo.get!(Upload, ctx.key)

    assert {:error, :not_found} = Attachments.download_url(ctx.uri)
    assert :ok = recover()
  end

  test "actual bytes and pixel dimensions are checked before making a message write", ctx do
    for bytes <- ["not a jpeg", ImageFixtures.png(8_001, 1)] do
      Req.Test.expect(Storage, fn object ->
        assert object.method == "GET" and
                 object.request_path == "/test-bucket/attachment-uploads/#{ctx.key}"

        send_resp(object, 200, bytes)
      end)

      assert %{"error" => "chat_image_invalid"} = ctx |> send_image() |> json_response(422)
      refute Repo.get(ImageSubmission, @submission)
      assert %Upload{chat_submission_id: nil} = Repo.get!(Upload, ctx.key)
    end
  end

  defp prepare_storage(key, bytes) do
    Req.Test.expect(Storage, fn upstream ->
      assert upstream.method == "GET" and
               upstream.request_path == "/test-bucket/attachment-uploads/#{key}"

      send_resp(upstream, 200, bytes)
    end)

    Req.Test.expect(Storage, fn upstream ->
      assert upstream.method == "PUT" and
               upstream.request_path == "/test-bucket/attachments/#{key}"

      assert get_req_header(upstream, "content-type") == ["image/png"]
      assert {:ok, ^bytes, _} = read_body(upstream)
      send_resp(upstream, 200, "")
    end)
  end

  defp send_image(ctx) do
    post(ctx.conn, ~p"/api/v1/chat/sessions/#{@session}/messages", %{
      content: ctx.body,
      submission_id: @submission,
      refs: [%{type: "attachment", id: ctx.key}]
    })
  end

  defp status(ctx) do
    ctx.conn
    |> get(~p"/api/v1/chat/sessions/#{@session}/submissions/#{@submission}")
    |> json_response(200)
  end

  defp assert_send(upstream, uri) do
    assert upstream.method == "POST" and upstream.request_path == @messages
    assert {:ok, body, _} = read_body(upstream)

    assert JSON.decode!(body) == %{
             "content" => "![paste](#{uri})",
             "submission_id" => @submission
           }
  end

  defp assert_receipt_request(upstream) do
    assert upstream.method == "GET" and upstream.request_path == @receipt
  end

  defp receipt, do: %{"message_id" => @message, "task_id" => @task}

  defp lookup_receipt(uri) do
    sha = :sha256 |> :crypto.hash("![paste](#{uri})") |> Base.encode16(case: :lower)
    Map.merge(receipt(), %{"submission_id" => @submission, "content_sha256" => sha})
  end

  defp recover, do: perform_job(ImageRecoveryWorker, %{id: @submission})
end
