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

  # The entry point deliberately discards exception terms: they can carry
  # signed URLs, credentials or response bodies. The last phase identifies the failure.
  def probe(env, transport \\ Req.Finch) do
    phase(:target, :local)
    {client, bucket} = target!(env)
    phase(:dependencies, :local)
    {:ok, _} = Application.ensure_all_started(:ex_oss)
    verify(%{client: client, bucket: bucket, transport: transport, marker: nil})
  catch
    _, _ ->
      IO.puts("probe=failed_or_inconclusive stop_and_preserve_bucket")
      :error
  end

  defp phase(step, phase), do: IO.puts("step=#{step} phase=#{phase}")
  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  # The same wrapper sees direct PUT/GET and ExOss COPY, before Req/ExAws
  # decode, normalize or discard any response. Never hand ambiguous writes
  # back to ExAws as retryable errors.
  def run(req) do
    %{step: step, transport: transport, marker: marker} = req.options.finch_private
    phase(step, :send)

    if step in [:occupied_copy, :wrong_source_copy, :fresh_copy] do
      create_only = Req.Request.get_header(req, "if-none-match") == ["*"]

      matches =
        case Req.Request.get_header(req, "x-amz-copy-source-if-match") do
          [etag] -> digest(etag) == marker
          _ -> :missing
        end

      IO.puts("step=#{step} create_only=#{create_only} matches_source_etag=#{matches}")
    end

    case send_once(transport, req) do
      {_, %Req.Response{status: status} = response} = result ->
        evidence(step, response, marker)

        if status in 200..299 or status == 412 or
             (req.method == :get and status == 404) or
             (req.method == :put and status in [401, 403]) do
          result
        else
          throw(:unexpected_response)
        end

      {_, %Req.TransportError{reason: reason}}
      when reason in [:nxdomain, :econnrefused, :econnreset, :timeout, :closed] ->
        IO.puts("step=#{step} phase=no_response reason=#{reason}")
        throw(:transport_failure)

      _ ->
        phase(step, :no_response)
        throw(:transport_failure)
    end
  end

  defp send_once(transport, req) do
    transport.run(req)
  catch
    _, _ -> :no_response
  end

  # Only synthetic object fingerprints and known response fields. Do not
  # echo arbitrary headers or XML (including Message, Resource and StringToSign).
  defp evidence(step, response, marker) do
    body = response.body

    IO.puts(
      "step=#{step} phase=response status=#{response.status} " <>
        "bytes=#{byte_size(body)} sha256=#{digest(body)} " <>
        "request_id=#{field(response, "x-amz-request-id", ~r/\A[0-9a-fA-F]{16}\z/)} " <>
        "etag=#{field(response, "etag", ~r/\A"[0-9a-fA-F]{32}"\z/)} " <>
        "type=#{field(response, "content-type", ~r/\Aapplication\/(?:pdf|octet-stream|xml)\z/)} " <>
        "marker=#{field(response, @marker, ["previous", marker])} " <>
        "range=#{field(response, "content-range", ~r/\Abytes 0-0\/\d{1,12}\z/)} " <>
        "xml_code=#{xml_code(body)}"
    )
  end

  defp field(response, name, pattern) do
    case Req.Response.get_header(response, name) do
      [] -> "-"
      [value] when is_list(pattern) -> if value in pattern, do: value, else: "redacted"
      [value] -> if Regex.match?(pattern, value), do: value, else: "redacted"
      _ -> "multiple"
    end
  end

  @codes ~w(AccessDenied InvalidAccessKeyId SignatureDoesNotMatch InvalidRequest
            InvalidArgument InvalidDigest BadDigest AuthorizationHeaderMalformed
            RequestTimeTooSkewed RequestExpired ExpiredToken InvalidToken
            NoSuchBucket NoSuchKey PreconditionFailed ConditionalRequestConflict
            NotImplemented MethodNotAllowed InternalError SlowDown MalformedXML)
  defp xml_code(body) do
    case Regex.run(~r/<Error\b[^>]*>\s*<Code>\s*([^<\s]+)\s*<\/Code>/, body) do
      [_, code] when code in @codes -> code
      [_, _] -> "other"
      nil -> "-"
    end
  end

  defp verify(ctx) do
    phase(:keys, :local)
    key = UUIDv7.generate() <> ".pdf"
    source = "attachment-uploads/" <> key
    taken = "attachments/" <> key
    other = "attachments/" <> UUIDv7.generate() <> ".pdf"
    IO.puts("synthetic keys: #{key}, #{Path.basename(other)}")

    src = "%PDF-probe"
    old = "old-object"
    grant = grant(:source_put, ctx, source, %{}, "application/pdf")
    saved = put(:source_put, ctx, grant, src)
    true = saved.status in 200..299
    [etag] = Req.Response.get_header(saved, "etag")
    marker = digest(etag)
    ctx = %{ctx | marker: marker}
    occupied = grant(:occupied_put, ctx, taken, %{@marker => "previous"}, @type_header)
    true = put(:occupied_put, ctx, occupied, old).status in 200..299
    before = snapshot(:before, ctx, taken)
    {^old, _, "previous", @type_header} = before

    # Preserve one independent read even when the COPY result is lost.
    # A successful read never resolves an ambiguous write or permits a retry.
    result =
      try do
        copy(:occupied_copy, ctx, source, taken, etag)
      catch
        _, _ ->
          phase(:occupied_copy, :inconclusive)
          :inconclusive
      end

    observed = snapshot(:after, ctx, taken)
    IO.puts("step=occupied_copy phase=assert unchanged=#{before == observed}")
    ^before = observed
    {:error, {:http_error, 412, _}} = result
    IO.puts("COPY: occupied 412, original bytes, ETag, type and marker intact")

    wrong = ~s("00000000000000000000000000000000")
    true = wrong != etag

    wrong_result = copy(:wrong_source_copy, ctx, source, other, wrong)
    phase(:wrong_source_copy, :assert)
    {:error, {:http_error, 412, _}} = wrong_result

    404 = get(:wrong_source_check, ctx, other).status
    fresh_result = copy(:fresh_copy, ctx, source, other, etag)
    phase(:fresh_copy, :assert)
    {:ok, ^other} = fresh_result
    {^src, _, ^marker, @type_header} = snapshot(:fresh_check, ctx, other)

    # Use an empty destination so a collision cannot mask a missing MIME check.
    extra = "attachment-uploads/" <> Path.basename(other)
    mime = grant(:mime_put, ctx, extra, %{}, "application/pdf")
    altered = %{mime | headers: Map.put(mime.headers, "content-type", "text/plain")}
    true = put(:mime_put, ctx, altered, src).status in [401, 403]
    404 = get(:mime_check, ctx, extra).status
    412 = put(:replay_put, ctx, grant, "new-content").status

    {^src, ^etag, _, "application/pdf"} =
      snapshot(:replay_check, ctx, source)

    range = %{"range" => "bytes=0-0"}
    partial = get(:range, ctx, source, range)
    206 = partial.status
    "%" = partial.body
    [^etag] = Req.Response.get_header(partial, "etag")
    ["application/pdf"] = Req.Response.get_header(partial, "content-type")
    expected = "bytes 0-0/#{byte_size(src)}"
    [^expected] = Req.Response.get_header(partial, "content-range")
    IO.puts("COPY: wrong source 412, fresh target OK; PUT replay 412; Range 206")
  end

  defp grant(step, ctx, key, headers, type) do
    phase(step, :sign)

    Storage.upload_credential(ctx.client, ctx.bucket, key, 120,
      headers: Map.put(headers, "if-none-match", "*"),
      content_type: type
    )
  end

  defp opts(step, ctx) do
    [
      adapter: __MODULE__,
      finch_private: %{step: step, transport: ctx.transport, marker: ctx.marker},
      retry: false,
      redirect: false,
      decode_body: false,
      receive_timeout: 4000
    ]
  end

  defp put(step, ctx, grant, bytes) do
    phase(step, :request)

    {:ok, response} =
      Req.put(grant.presigned_url, [headers: grant.headers, body: bytes] ++ opts(step, ctx))

    phase(step, :assert)
    response
  end

  defp get(step, ctx, key, headers \\ %{}) do
    phase(step, :sign)
    url = Storage.authorize_download_url(ctx.client, ctx.bucket, key, 120, headers: headers)
    phase(step, :request)
    {:ok, response} = Req.get(url, [headers: headers] ++ opts(step, ctx))
    phase(step, :assert)
    response
  end

  defp snapshot(step, ctx, key) do
    %Req.Response{status: 200} = response = get(step, ctx, key)
    [etag] = Req.Response.get_header(response, "etag")
    [type] = Req.Response.get_header(response, "content-type")
    {response.body, etag, List.first(Req.Response.get_header(response, @marker)), type}
  end

  defp copy(step, ctx, source, target, etag) do
    Application.put_env(:ex_aws, :req_opts, opts(step, ctx))

    phase(step, :sign)

    result =
      Storage.run(ctx.client, %StorageTask{
        source: {:cloud, ctx.bucket, source},
        target: {:cloud, ctx.bucket, target},
        opts: [
          headers: %{
            "x-amz-copy-source-if-match" => etag,
            "if-none-match" => "*",
            "x-amz-metadata-directive" => "REPLACE",
            @marker => ctx.marker,
            "content-type" => @type_header,
            "content-disposition" => "attachment",
            "cache-control" => "private, no-store"
          }
        ]
      })

    phase(step, :returned)
    result
  end
end
