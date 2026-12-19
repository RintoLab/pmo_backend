# Disposable bucket only. No deletes: keep evidence even on a partial failure.
defmodule CopyProbe do
  alias ExOss.{Client, Storage, StorageTask}
  @endpoint "http://minio:9000"
  @marker "x-amz-meta-rinto-source-etag"
  @type_header "application/octet-stream"

  def target!(env) do
    test = env["ATTACHMENT_TEST_S3_BUCKET"]
    work = env["SANDBOX_WORK_BUCKET"]
    true = valid_bucket?(work) and valid_bucket?(test) and test != work
    ^test = env["APPROVED_DISPOSABLE_BUCKET"]
    @endpoint = env["ATTACHMENT_TEST_S3_ENDPOINT"]
    @endpoint = Map.get(env, "ATTACHMENT_TEST_S3_DOWNLOAD_ENDPOINT", @endpoint)
    false = Enum.any?(Map.keys(env), &String.starts_with?(&1, ["MINIO_ROOT_", "RINTO_S3_"]))

    client =
      Client.new(
        provider: :custom,
        bucket_addressing: :path,
        endpoint: @endpoint,
        access_key_id: required!(env, "ATTACHMENT_TEST_S3_ACCESS_KEY"),
        secret_access_key: required!(env, "ATTACHMENT_TEST_S3_SECRET_KEY"),
        region: required!(env, "ATTACHMENT_TEST_S3_REGION")
      )

    {client, test}
  end

  defp required!(env, name) do
    value = Map.fetch!(env, name)
    true = String.trim(value) != ""
    value
  end

  defp valid_bucket?(s),
    do: is_binary(s) and Regex.match?(~r/^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$/, s)

  # ExAws normally retries ambiguous writes. Stop on the first unexpected wire result.
  def run(req) do
    case Req.Finch.run(req) do
      {_, %Req.Response{status: status}} = result when status in 200..299 or status == 412 ->
        result

      {_, %Req.Response{status: status}} = result when req.method == :get and status == 404 ->
        result

      {_, %Req.Response{status: status}} = result
      when req.method == :put and status in [401, 403] ->
        result

      _ ->
        throw(:unexpected_copy_response)
    end
  end

  def verify({client, bucket}, adapter \\ __MODULE__) do
    Application.put_env(:ex_aws, :req_opts, adapter: adapter, receive_timeout: 4000)
    key = UUIDv7.generate() <> ".pdf"
    source = "attachment-uploads/" <> key
    taken = "attachments/" <> key
    other = "attachments/" <> UUIDv7.generate() <> ".pdf"
    IO.puts("synthetic keys: #{key}, #{Path.basename(other)}")

    opts = [
      adapter: adapter,
      retry: false,
      redirect: false,
      decode_body: false,
      receive_timeout: 4000
    ]

    src = "%PDF-probe"
    old = "old-object"
    grant = grant(client, bucket, source, %{}, "application/pdf")
    saved = put(grant, src, opts)
    true = saved.status in 200..299
    [etag] = Req.Response.get_header(saved, "etag")
    marker = Base.encode16(:crypto.hash(:sha256, etag), case: :lower)
    occupied = grant(client, bucket, taken, %{@marker => "previous"}, @type_header)
    true = put(occupied, old, opts).status in 200..299
    before = snapshot(client, bucket, taken, opts)
    {^old, _, "previous", @type_header} = before

    result = copy(client, bucket, source, taken, etag, marker)
    ^before = snapshot(client, bucket, taken, opts)
    {:error, {:http_error, 412, _}} = result
    hash = Base.encode16(:crypto.hash(:sha256, old), case: :lower)

    IO.puts(
      "COPY: occupied 412, #{byte_size(old)} bytes sha256=#{hash}, ETag, type and marker intact"
    )

    wrong = ~s("00000000000000000000000000000000")
    true = wrong != etag
    {:error, {:http_error, 412, _}} = copy(client, bucket, source, other, wrong, marker)
    404 = get(client, bucket, other, opts).status
    {:ok, ^other} = copy(client, bucket, source, other, etag, marker)
    {^src, _, ^marker, @type_header} = snapshot(client, bucket, other, opts)

    # Use an empty destination so a collision cannot mask a missing MIME check.
    extra = "attachment-uploads/" <> Path.basename(other)
    mime = grant(client, bucket, extra, %{}, "application/pdf")
    altered = %{mime | headers: Map.put(mime.headers, "content-type", "text/plain")}
    true = put(altered, src, opts).status in [401, 403]
    404 = get(client, bucket, extra, opts).status
    412 = put(grant, "new-content", opts).status
    {^src, ^etag, _, "application/pdf"} = snapshot(client, bucket, source, opts)
    range = %{"range" => "bytes=0-0"}
    partial = get(client, bucket, source, opts, range)
    206 = partial.status
    "%" = partial.body
    [^etag] = Req.Response.get_header(partial, "etag")
    ["application/pdf"] = Req.Response.get_header(partial, "content-type")
    expected = "bytes 0-0/#{byte_size(src)}"
    [^expected] = Req.Response.get_header(partial, "content-range")
    IO.puts("COPY: wrong source 412, fresh target OK; PUT replay 412; Range 206")
  end

  defp grant(client, bucket, key, headers, type) do
    Storage.upload_credential(client, bucket, key, 120,
      headers: Map.put(headers, "if-none-match", "*"),
      content_type: type
    )
  end

  defp put(grant, bytes, opts) do
    {:ok, response} = Req.put(grant.presigned_url, [headers: grant.headers, body: bytes] ++ opts)
    response
  end

  defp get(client, bucket, key, opts, headers \\ %{}) do
    url = Storage.authorize_download_url(client, bucket, key, 120, headers: headers)
    {:ok, response} = Req.get(url, [headers: headers] ++ opts)
    response
  end

  defp snapshot(client, bucket, key, opts) do
    %Req.Response{status: 200} = response = get(client, bucket, key, opts)
    [etag] = Req.Response.get_header(response, "etag")
    [type] = Req.Response.get_header(response, "content-type")
    {response.body, etag, List.first(Req.Response.get_header(response, @marker)), type}
  end

  defp copy(client, bucket, source, target, etag, marker) do
    Storage.run(client, %StorageTask{
      source: {:cloud, bucket, source},
      target: {:cloud, bucket, target},
      opts: [
        headers: %{
          "x-amz-copy-source-if-match" => etag,
          "if-none-match" => "*",
          "x-amz-metadata-directive" => "REPLACE",
          @marker => marker,
          "content-type" => @type_header,
          "content-disposition" => "attachment",
          "cache-control" => "private, no-store"
        }
      ]
    })
  end
end
