defmodule RintoPMO.Attachments.S3IntegrationTest do
  use RintoPMO.DataCase, async: false

  alias ExOss.{Client, StorageTask, UploadCredential}
  alias ExOss.Storage, as: OSS
  alias RintoPMO.{Attachments, ImageFixtures}
  alias RintoPMO.Attachments.{Attachment, ChatImages, CleanupWorker, Key, Storage, Upload}
  alias RintoPMO.Documents
  alias RintoPMO.MulticaChat.Client, as: ChatClient
  alias RintoPMO.MulticaChat.ImageSend

  unless System.get_env("ATTACHMENT_TEST_S3_ENDPOINT") do
    @moduletag skip: "requires an explicitly configured private bucket on a disposable S3 service"
  end

  setup do
    endpoint = System.fetch_env!("ATTACHMENT_TEST_S3_ENDPOINT")

    storage = [
      endpoint: endpoint,
      download_endpoint: System.get_env("ATTACHMENT_TEST_S3_DOWNLOAD_ENDPOINT", endpoint),
      bucket: System.fetch_env!("ATTACHMENT_TEST_S3_BUCKET"),
      access_key_id: System.fetch_env!("ATTACHMENT_TEST_S3_ACCESS_KEY"),
      secret_access_key: System.fetch_env!("ATTACHMENT_TEST_S3_SECRET_KEY"),
      region: System.get_env("ATTACHMENT_TEST_S3_REGION", "us-east-1")
    ]

    original = Application.fetch_env!(:rinto_pmo, Storage)
    req_opts = Application.fetch_env!(:ex_aws, :req_opts)
    Application.put_env(:rinto_pmo, Storage, storage)
    Application.delete_env(:ex_aws, :req_opts)

    on_exit(fn ->
      Application.put_env(:rinto_pmo, Storage, original)
      Application.put_env(:ex_aws, :req_opts, req_opts)
    end)

    %{actor: insert(:actor), storage: storage}
  end

  test "legacy image URI and bound file read privately; expired objects are deleted idempotently",
       ctx do
    bytes = ImageFixtures.png()
    assert {:ok, image} = Attachments.create_attachment(%{actor_id: ctx.actor.id, content: bytes})
    on_exit(fn -> assert :ok = Storage.delete(image.id) end)
    assert {:ok, ^bytes} = Attachments.read_attachment(image)
    assert {:ok, url, 300} = Attachments.download_url("rinto://attachment/#{image.id}")
    assert {:ok, %{status: 200, body: ^bytes}} = Req.get(url, retry: false)
    assert {:ok, %{status: unauthorized}} = Req.get(strip_query(url), retry: false)
    assert unauthorized in [401, 403]
    assert {:ok, %{status: refused}} = Req.put(url, body: "not a write grant", retry: false)
    assert refused in [401, 403]

    file =
      insert(:attachment,
        actor: ctx.actor,
        extension: "pdf",
        mime_type: "application/pdf",
        width: nil,
        height: nil,
        checksum: nil
      )

    key = Key.from_record(file)
    assert :ok = Storage.write(key, "%PDF example", "application/octet-stream")
    on_exit(fn -> assert :ok = Storage.delete(key) end)
    assert {:error, :not_found} = Attachments.download_url("rinto://attachment/#{file.id}")
    assert {:ok, file_url, 300} = Attachments.download_url("rinto://attachment/#{key}")

    assert {:ok, %{status: 200, body: "%PDF example"} = downloaded} =
             Req.get(file_url, retry: false)

    assert Req.Response.get_header(downloaded, "content-type") == ["application/octet-stream"]
    assert Req.Response.get_header(downloaded, "content-disposition") == ["attachment"]
    assert Req.Response.get_header(downloaded, "cache-control") == ["private, no-store"]

    upload = pending(ctx.actor, DateTime.add(DateTime.utc_now(), -1))
    pending_key = Key.from_record(upload)

    on_exit(fn ->
      assert :ok = Storage.delete_upload(pending_key)
      assert :ok = Storage.delete(pending_key)
    end)

    # Seed both legacy locations via public operations; this is not a PMO
    # grant or a binding. A failed old save may have created the private copy.
    staged = "attachment-uploads/#{pending_key}"
    assert {:ok, ^staged} = seed(ctx, staged, "pending")
    assert :ok = Storage.write(pending_key, "rollback copy", "application/octet-stream")
    assert :ok = CleanupWorker.perform(%Oban.Job{})
    assert :ok = CleanupWorker.perform(%Oban.Job{})
    refute Repo.get(Upload, upload.id)
    assert {:error, :enoent} = Storage.read(pending_key)
    assert {:ok, %{status: 404}} = Req.get(object_url(ctx, staged), retry: false)
    assert {:ok, ^bytes} = Attachments.read_attachment(image)
    assert Repo.get(Attachment, file.id)
  end

  test "default storage signs one staging key and cannot bind before the client writes", ctx do
    assert {:ok, upload} =
             Attachments.prepare_upload(%{
               actor_id: ctx.actor.id,
               content_type: "application/pdf"
             })

    key = upload.res_key
    uri = upload.uri
    grant = upload.upload
    assert grant.method == "PUT"
    assert grant.headers["if-none-match"] == "*"

    on_exit(fn ->
      assert :ok = Storage.delete_upload(key)
      assert :ok = Storage.delete(key)
    end)

    wrong_key = String.replace(grant.url, "/attachment-uploads/", "/attachments/", global: false)
    assert wrong_key != grant.url

    assert {:ok, %{status: refused}} =
             Req.put(wrong_key, headers: grant.headers, body: "wrong", retry: false)

    assert refused in [401, 403]

    assert {:error, :unresolvable_references, %{reason: :object_missing}} =
             Documents.create_document(%{
               actor_id: ctx.actor.id,
               project_id: insert(:project).id,
               title: "Pending upload has no bytes yet",
               markdown: "[file](#{uri})"
             })

    assert Repo.get(Upload, Key.id(key))
    refute Repo.get(Attachment, Key.id(key))
    assert {:error, :not_found} = Attachments.download_url(uri)
  end

  test "the SDK refuses length signing but RustFS enforces conditional PUT and COPY",
       ctx do
    key = UUIDv7.generate() <> ".pdf"
    staged = "attachment-uploads/#{key}"
    final = "attachments/#{key}"
    original = "%PDF-1.7 issued payload"
    replay = "%PDF-1.7 replay payload"
    length_header = Integer.to_string(byte_size(original))
    {client, bucket} = client(ctx)

    on_exit(fn ->
      assert :ok = Storage.delete_upload(key)
      assert :ok = Storage.delete(key)
    end)

    assert_raise ArgumentError, "content-length is managed by ExOss", fn ->
      OSS.upload_credential(client, bucket, staged, 60,
        headers: %{"content-length" => length_header}
      )
    end

    assert %UploadCredential{headers: headers, presigned_url: url} =
             OSS.upload_credential(client, bucket, staged, 60,
               content_type: "application/pdf",
               headers: %{"if-none-match" => "*"}
             )

    assert headers["if-none-match"] == "*"

    assert {:ok, %{status: status} = saved} =
             Req.put(url, headers: headers, body: original, retry: false)

    assert status in 200..299
    assert {:ok, %{status: 200, body: ^original}} = Req.get(object_url(ctx, staged), retry: false)
    assert [etag] = Req.Response.get_header(saved, "etag")

    assert {:ok, meta} = OSS.metadata(client, bucket, staged)
    assert meta == %{file_size: byte_size(original), mime_type: "application/pdf"}

    # Probe raw COPY support, not the PMO save path: the ETag here came from
    # the PUT response, not a trusted server-side inspection of a pending key.
    wrong_etag = ~s("00000000000000000000000000000000")
    assert wrong_etag != etag

    assert {:error, {:http_error, 412, _}} =
             conditional_copy(client, bucket, staged, final, wrong_etag)

    assert {:ok, %{status: 404}} = Req.get(object_url(ctx, final), retry: false)
    assert {:ok, ^final} = conditional_copy(client, bucket, staged, final, etag)
    assert {:error, {:http_error, 412, _}} = conditional_copy(client, bucket, staged, final, etag)

    assert byte_size(replay) == byte_size(original)
    assert {:ok, %{status: 412}} = Req.put(url, headers: headers, body: replay, retry: false)
    assert {:ok, %{status: 200, body: ^original}} = Req.get(object_url(ctx, staged), retry: false)
    assert {:ok, %{status: 200, body: ^original}} = Req.get(object_url(ctx, final), retry: false)
  end

  test "a real copy survives save rollback and only matching provenance can bind on retry", ctx do
    assert {:ok, upload} =
             Attachments.prepare_upload(%{actor_id: ctx.actor.id, content_type: "text/plain"})

    key = upload.res_key
    application_id = Key.id(key)

    on_exit(fn ->
      assert :ok = Storage.delete_upload(key)
      assert :ok = Storage.delete(key)
    end)

    assert %{status: status} =
             Req.put!(upload.upload.url,
               headers: upload.upload.headers,
               body: "original",
               retry: false
             )

    assert status in 200..299

    markdown = "[file](#{upload.uri})"
    assert {:error, :image_not_ready} = ChatImages.bind_for_send(ctx.actor.id, markdown)

    # Match size and MIME so the retry guard must check source provenance.
    assert :ok = Storage.write(key, "foreign!", "application/octet-stream")

    assert {:error, {:unresolvable_references, %{reason: :object_changed}}} =
             Repo.transact(fn repo -> Attachments.bind_references(repo, [markdown]) end)

    assert {:ok, "foreign!"} = Storage.read(key)
    assert {:error, :not_found} = Attachments.download_url(upload.uri)
    assert :ok = Storage.delete(key)

    assert {:error, :forced_rollback} =
             Repo.transact(fn repo ->
               assert :ok = Attachments.bind_references(repo, [markdown])
               {:error, :forced_rollback}
             end)

    assert {:ok, "original"} = Storage.read(key)
    assert Repo.get(Upload, application_id)
    assert {:error, :not_found} = Attachments.download_url(upload.uri)

    assert {:ok, _doc} =
             Documents.create_document(%{
               actor_id: ctx.actor.id,
               project_id: insert(:project).id,
               title: "Saved after COPY retry",
               markdown: markdown
             })

    assert {:ok, url, 300} = Attachments.download_url(upload.uri)
    assert %{status: 200, body: "original"} = Req.get!(url, retry: false)
  end

  test "the chat grant accepts an image over the old limit only at its staging key", ctx do
    assert {:ok, grant} =
             Attachments.prepare_chat_image_upload(ctx.actor.id, "paste.png", "image/png")

    %{res_key: key, uri: uri, upload: %{url: url, headers: headers}} = grant
    assert headers == %{"content-type" => "image/png"}
    staged = "attachment-uploads/#{key}"

    on_exit(fn ->
      assert :ok = Storage.delete_upload(key)
      assert :ok = Storage.delete(key)
    end)

    assert %Upload{purpose: :chat_image} = Repo.get!(Upload, key)

    wrong_key = String.replace(url, "/attachment-uploads/", "/attachments/", global: false)

    assert {:ok, %{status: refused}} =
             Req.put(wrong_key, headers: headers, body: "wrong", retry: false)

    assert refused in [401, 403]
    assert {:error, :enoent} = Storage.read(key)

    wrong_type = Map.put(headers, "content-type", "image/jpeg")

    assert {:ok, %{status: refused}} =
             Req.put(url, headers: wrong_type, body: "wrong", retry: false)

    assert refused in [401, 403]

    size = Attachments.max_bytes() + 1
    bytes = ImageFixtures.png_of_size(size)
    assert {:ok, %{status: status}} = Req.put(url, headers: headers, body: bytes, retry: false)
    assert status in 200..299

    {client, bucket} = client(ctx)
    assert {:ok, %{file_size: ^size}} = OSS.metadata(client, bucket, staged)

    assert {:error, :unresolvable_references, %{reason: :attachment_not_found}} =
             Documents.create_document(%{
               actor_id: ctx.actor.id,
               project_id: insert(:project).id,
               title: "Pending chat image cannot bind as a document attachment",
               markdown: "![paste](#{uri})"
             })

    assert {:error, :not_found} = Attachments.download_url(uri)
    assert :ok = Attachments.cleanup_expired(DateTime.utc_now())
    assert Repo.get(Upload, key)

    assert :ok = Attachments.cleanup_expired(grant.bind_expires_at)
    assert :ok = Attachments.cleanup_expired(grant.bind_expires_at)
    refute Repo.get(Upload, key)
    assert {:ok, %{status: 404}} = Req.get(object_url(ctx, staged), retry: false)
  end

  test "the sent image is the checked private copy, not the staging key the browser can rewrite",
       ctx do
    old_client = Application.get_env(:rinto_pmo, ChatClient)
    session = Ecto.UUID.generate()
    submission = Ecto.UUID.generate()
    message = Ecto.UUID.generate()
    task = Ecto.UUID.generate()

    Application.put_env(:rinto_pmo, ChatClient,
      origin: "https://multica.example.test",
      token: "mul_s3_test",
      workspace_id: session,
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      if old_client,
        do: Application.put_env(:rinto_pmo, ChatClient, old_client),
        else: Application.delete_env(:rinto_pmo, ChatClient)
    end)

    Req.Test.verify_on_exit!()
    size = Attachments.max_bytes() + 1
    bytes = ImageFixtures.png_of_size(size)

    # The declared JPEG is only a staging header. The saved copy has the
    # actual PNG type and dimensions, and the old byte cap must not apply.
    assert {:ok, grant} =
             Attachments.prepare_chat_image_upload(ctx.actor.id, "paste.jpg", "image/jpeg")

    %{res_key: key, uri: uri, upload: %{url: url, headers: headers}} = grant
    body = "![paste](#{uri})"

    on_exit(fn ->
      assert :ok = Storage.delete_upload(key)
      assert :ok = Storage.delete(key)
    end)

    assert {:ok, %{status: 200}} = Req.put(url, headers: headers, body: bytes, retry: false)

    Req.Test.expect(__MODULE__, fn upstream ->
      assert upstream.method == "POST"
      assert upstream.request_path == "/api/chat/sessions/#{session}/messages"
      assert {:ok, body_json, _} = Plug.Conn.read_body(upstream)
      assert JSON.decode!(body_json) == %{"content" => body, "submission_id" => submission}
      assert %Attachment{byte_size: ^size, mime_type: "image/png"} = Repo.get!(Attachment, key)
      assert {:ok, _download, _expires} = Attachments.download_url(uri)

      assert {:ok, %{status: 200}} =
               Req.put(url, headers: headers, body: ImageFixtures.png(2, 2), retry: false)

      upstream
      |> Plug.Conn.put_status(201)
      |> Req.Test.json(%{"message_id" => message, "task_id" => task})
    end)

    assert {:ok, %{"message_id" => ^message, "task_id" => ^task}} =
             ImageSend.send(ctx.actor.id, session, submission, body)

    assert %Attachment{mime_type: "image/png", byte_size: ^size, width: 1, height: 1} =
             attachment = Repo.get!(Attachment, key)

    assert {:ok, ^bytes} = Attachments.read_attachment(attachment)
    assert :ok = Attachments.cleanup_expired(grant.bind_expires_at)
    refute Repo.get(Upload, key)
    assert {:ok, ^bytes} = Attachments.read_attachment(attachment)

    assert {:ok, %{status: 404}} =
             Req.get(object_url(ctx, "attachment-uploads/#{key}"), retry: false)
  end

  defp conditional_copy(client, bucket, source, target, etag) do
    OSS.run(client, %StorageTask{
      source: {:cloud, bucket, source},
      target: {:cloud, bucket, target},
      opts: [headers: %{"x-amz-copy-source-if-match" => etag, "if-none-match" => "*"}]
    })
  end

  defp pending(actor, expires_at) do
    Repo.insert!(%Upload{
      id: UUIDv7.generate(),
      actor_id: actor.id,
      content_type: "application/pdf",
      extension: "pdf",
      bind_expires_at: expires_at
    })
  end

  defp seed(ctx, key, bytes) do
    {client, bucket} = client(ctx)
    OSS.run(client, %StorageTask{source: {:content, bytes}, target: {:cloud, bucket, key}})
  end

  defp object_url(ctx, key) do
    {client, bucket} = client(ctx)
    OSS.authorize_download_url(client, bucket, key, 60, [])
  end

  defp client(ctx) do
    options = Keyword.take(ctx.storage, [:endpoint, :access_key_id, :secret_access_key, :region])
    {Client.new(options ++ [provider: :custom, bucket_addressing: :path]), ctx.storage[:bucket]}
  end

  defp strip_query(url), do: url |> URI.parse() |> Map.put(:query, nil) |> URI.to_string()
end
