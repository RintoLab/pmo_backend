defmodule RintoPMO.Attachments.S3IntegrationTest do
  use RintoPMO.DataCase, async: false

  alias ExOss.{Client, StorageTask, UploadCredential}
  alias ExOss.Storage, as: OSS
  alias RintoPMO.{Attachments, ImageFixtures}
  alias RintoPMO.Attachments.{Attachment, CleanupWorker, Key, Storage, Upload}
  alias RintoPMO.Documents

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

  test "a PUT without a signed length accepts oversize bytes; PMO issues no grant and cannot bind",
       ctx do
    assert {:error, {:unsupported_capability, :direct_upload_unverified}} =
             Attachments.prepare_upload(%{
               actor_id: ctx.actor.id,
               content_type: "application/pdf"
             })

    assert Repo.aggregate(Upload, :count) == 0

    upload = pending(ctx.actor, DateTime.add(DateTime.utc_now(), 600))
    key = Key.from_record(upload)
    staged = "attachment-uploads/#{key}"
    uri = "rinto://attachment/#{key}"

    on_exit(fn ->
      assert :ok = Storage.delete_upload(key)
      assert :ok = Storage.delete(key)
    end)

    # Deliberately do not expose this SDK credential through PMO. RustFS
    # enforces the signed key, but accepts a file beyond the PMO limit.
    {client, bucket} = client(ctx)

    assert %UploadCredential{uptoken: nil, headers: headers, presigned_url: url} =
             OSS.upload_credential(client, bucket, staged, 60, content_type: "application/pdf")

    wrong_key = String.replace(url, "/attachment-uploads/", "/attachments/", global: false)
    assert wrong_key != url

    assert {:ok, %{status: refused}} =
             Req.put(wrong_key, headers: headers, body: "wrong", retry: false)

    assert refused in [401, 403]

    refute Map.has_key?(headers, "content-length")

    pdf = "%PDF-1.7 normal direct PUT"
    assert {:ok, %{status: status}} = Req.put(url, headers: headers, body: pdf, retry: false)
    assert status in 200..299
    assert {:ok, %{status: 200, body: ^pdf}} = Req.get(object_url(ctx, staged), retry: false)

    oversized = Attachments.max_bytes() + 1

    assert {:ok, %{status: status}} =
             Req.put(url, headers: headers, body: :binary.copy("x", oversized), retry: false)

    assert status in 200..299
    assert {:ok, %{file_size: ^oversized}} = OSS.metadata(client, bucket, staged)

    project = insert(:project)

    assert {:error, :unresolvable_references,
            %{uris: [^uri], reason: {:unsupported_capability, :direct_upload_unverified}}} =
             Documents.create_document(%{
               actor_id: ctx.actor.id,
               project_id: project.id,
               title: "Old pending upload",
               markdown: "[file](#{uri})"
             })

    assert Repo.get(Upload, upload.id)
    refute Repo.get(Attachment, upload.id)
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
    Application.put_env(
      :rinto_pmo,
      Storage,
      Keyword.put(ctx.storage, :direct_upload_verified, true)
    )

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
