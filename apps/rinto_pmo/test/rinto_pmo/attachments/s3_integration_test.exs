defmodule RintoPMO.Attachments.S3IntegrationTest do
  use RintoPMO.DataCase, async: false

  alias ExOss.{Client, UploadCredential}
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

  test "the SDK's PUT is not a bounded POST; PMO issues nothing and keeps old applications",
       ctx do
    assert {:error, {:unsupported_capability, :size_limited_post}} =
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
    oversized = Attachments.max_bytes() + 1

    assert {:ok, %{status: status}} =
             Req.put(url, headers: headers, body: :binary.copy("x", oversized), retry: false)

    assert status in 200..299
    assert {:ok, %{file_size: ^oversized}} = OSS.metadata(client, bucket, staged)

    project = insert(:project)

    assert {:error, :unresolvable_references,
            %{uris: [^uri], reason: {:unsupported_capability, :conditional_promotion}}} =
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
    assert {:error, :not_found} = Attachments.download_url(uri)
    assert :ok = Attachments.cleanup_expired(DateTime.utc_now())
    assert Repo.get(Upload, key)

    assert :ok = Attachments.cleanup_expired(grant.bind_expires_at)
    assert :ok = Attachments.cleanup_expired(grant.bind_expires_at)
    refute Repo.get(Upload, key)
    assert {:ok, %{status: 404}} = Req.get(object_url(ctx, staged), retry: false)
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
    OSS.run(client, %ExOss.StorageTask{source: {:content, bytes}, target: {:cloud, bucket, key}})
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
