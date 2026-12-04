defmodule RintoPMO.Attachments.S3IntegrationTest do
  use RintoPMO.DataCase, async: false

  alias ExOss.Storage.S3Signer
  alias RintoPMO.Attachments
  alias RintoPMO.Attachments.{Attachment, Key, Storage, Upload}
  alias RintoPMO.Documents

  @endpoint System.get_env("ATTACHMENT_TEST_S3_ENDPOINT")
  @pdf "%PDF-1.7 non-image file"

  if is_nil(@endpoint) do
    @moduletag skip: "requires an explicitly configured disposable S3 server"
  end

  setup do
    bucket = "rinto-test-#{System.unique_integer([:positive])}-#{System.os_time(:second)}"

    creds = %{
      access_key_id: System.fetch_env!("ATTACHMENT_TEST_S3_ACCESS_KEY"),
      secret_access_key: System.fetch_env!("ATTACHMENT_TEST_S3_SECRET_KEY"),
      region: System.get_env("ATTACHMENT_TEST_S3_REGION", "us-east-1")
    }

    original_storage = Application.fetch_env!(:rinto_pmo, Storage)
    original_attachments = Application.fetch_env!(:rinto_pmo, Attachments)

    storage =
      Keyword.merge(Map.to_list(creds),
        endpoint: @endpoint,
        download_endpoint: @endpoint,
        bucket: bucket
      )

    Application.put_env(:rinto_pmo, Storage, storage)

    Application.put_env(
      :rinto_pmo,
      Attachments,
      Keyword.put(original_attachments, :upload_expires_in, 4)
    )

    assert bucket_request(:put, bucket, creds).status in 200..299

    on_exit(fn ->
      Application.put_env(:rinto_pmo, Storage, original_storage)
      Application.put_env(:rinto_pmo, Attachments, original_attachments)
      assert bucket_request(:delete, bucket, creds).status in 200..299
    end)

    %{actor: insert(:actor), project: insert(:project), storage: storage}
  end

  test "S3 enforces POST policy and expiry independently of binding, and final GET is immutable",
       ctx do
    assert {:ok, upload} =
             Attachments.prepare_upload(%{
               actor_id: ctx.actor.id,
               content_type: "application/pdf",
               filename: "file.pdf"
             })

    clean_objects_on_exit(ctx.storage, upload.res_key)

    assert Repo.get!(Upload, Key.id(upload.res_key)).content_type == "application/pdf"
    refute Repo.get(Attachment, Key.id(upload.res_key))
    assert {:error, :not_found} = Attachments.download_url(upload.uri)

    final_key = "attachments/#{upload.res_key}"

    assert post(upload, @pdf, %{"key" => final_key}).status in 400..499
    assert post(upload, @pdf, %{"Content-Type" => "text/plain"}).status in 400..499
    assert post(upload, :binary.copy("x", Attachments.max_bytes() + 1)).status in 400..499
    assert {:error, :enoent} = Storage.head_upload(upload.res_key)

    assert post(upload, @pdf).status in 200..299
    await_expiry(upload.upload_expires_at)
    assert post(upload, "expired replay").status in 400..499
    assert DateTime.before?(DateTime.utc_now(), upload.bind_expires_at)

    assert {:ok, _document} =
             Documents.create_document(%{
               actor_id: ctx.actor.id,
               project_id: ctx.project.id,
               title: "S3 direct upload",
               markdown: "[PDF](#{upload.uri})"
             })

    assert %Attachment{byte_size: size, width: nil} =
             Repo.get!(Attachment, Key.id(upload.res_key))

    assert size == byte_size(@pdf)
    assert {:ok, url, 300} = Attachments.download_url(upload.uri)
    assert %Req.Response{status: 200, body: @pdf} = Req.get!(url, retry: false)
    assert Req.put!(url, body: "not a PUT grant", retry: false).status in 400..499
    assert %Req.Response{status: 200, body: @pdf} = Req.get!(url, retry: false)
  end

  test "reusing a still-valid POST cannot overwrite bound bytes or a private promotion", ctx do
    assert {:ok, upload} =
             Attachments.prepare_upload(%{
               actor_id: ctx.actor.id,
               content_type: "application/pdf"
             })

    clean_objects_on_exit(ctx.storage, upload.res_key)

    assert post(upload, @pdf).status in 200..299

    assert {:ok, _document} =
             Documents.create_document(%{
               actor_id: ctx.actor.id,
               project_id: ctx.project.id,
               title: "S3 replay",
               markdown: "![PDF](#{upload.uri})"
             })

    assert post(upload, "replayed bytes").status in 200..299
    assert {:ok, %{etag: replay_etag}} = Storage.head_upload(upload.res_key)
    assert :precondition_failed = Storage.promote(upload.res_key, replay_etag)
    assert {:ok, url, 300} = Attachments.download_url(upload.uri)
    assert %Req.Response{status: 200, body: @pdf} = Req.get!(url, retry: false)
  end

  defp clean_objects_on_exit(storage, id) do
    on_exit(fn ->
      original = Application.fetch_env!(:rinto_pmo, Storage)
      Application.put_env(:rinto_pmo, Storage, storage)

      try do
        assert :ok = Storage.delete_upload(id)
        assert :ok = Storage.delete(id)
      after
        Application.put_env(:rinto_pmo, Storage, original)
      end
    end)
  end

  defp bucket_request(method, bucket, creds) do
    {:ok, url} = S3Signer.presign(method, @endpoint, "/#{bucket}", creds, 60, %{})
    Req.request!(method: method, url: url, retry: false)
  end

  defp post(upload, bytes, overrides \\ %{}) do
    fields = Map.merge(upload.upload.fields, overrides)

    Req.post!(upload.upload.url,
      form_multipart: Map.to_list(fields) ++ [{"file", {bytes, filename: "file.pdf"}}],
      retry: false
    )
  end

  defp await_expiry(expires_at) do
    until_expired = max(0, DateTime.diff(expires_at, DateTime.utc_now(), :millisecond))
    Process.send_after(self(), :upload_expired, until_expired + 1_000)
    assert_receive :upload_expired, until_expired + 2_000
  end
end
