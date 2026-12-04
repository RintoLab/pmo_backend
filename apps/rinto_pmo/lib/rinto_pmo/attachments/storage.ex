defmodule RintoPMO.Attachments.Storage do
  @moduledoc "Stores attachment bytes in a private, path-style S3 bucket."

  require Logger

  alias ExAws.Auth
  alias ExOss.Storage.S3Signer

  @expires_in 300
  @staging_prefix "attachment-uploads/"
  # Lifecycle requests run while a database transaction holds the upload row. Bound
  # pool checkout, connect, inactivity and the whole HTTP/1 response, with no retries.
  @locked_options [
    finch: [
      protocols: [:http1],
      conn_opts: [transport_opts: [timeout: 2_000]],
      pool_timeout: 2_000,
      receive_timeout: 3_000,
      request_timeout: 4_000
    ]
  ]

  @spec write(UUIDv7.t(), binary(), String.t()) :: :ok | {:error, atom()}
  def write(id, bytes, mime_type) do
    request(:put, object_key(id), %{"content-type" => mime_type}, body: bytes)
  end

  def read(id), do: request(:get, object_key(id), %{}, [])
  def delete(id), do: request(:delete, object_key(id), %{}, @locked_options)
  def delete_upload(id), do: request(:delete, staging_key(id), %{}, @locked_options)
  def head_upload(id), do: request(:head, staging_key(id), %{}, @locked_options)
  def head_attachment(id), do: request(:head, object_key(id), %{}, @locked_options)

  @doc "Creates a signed S3 POST constrained to one staging key, one type and actual file size."
  def prepare_upload(id, content_type, max_bytes, now, expires_at) do
    config = Application.fetch_env!(:rinto_pmo, __MODULE__)

    case Auth.validate_config(credentials(config)) do
      {:ok, credentials} ->
        datetime = {Date.to_erl(DateTime.to_date(now)), Time.to_erl(DateTime.to_time(now))}
        bucket = config[:bucket]
        fields = post_fields(credentials, datetime, staging_key(id), content_type)
        conditions = [%{"bucket" => bucket}, ["content-length-range", 1, max_bytes]]
        conditions = conditions ++ Enum.map(fields, fn {key, value} -> %{key => value} end)

        policy =
          %{"expiration" => DateTime.to_iso8601(expires_at), "conditions" => conditions}
          |> JSON.encode!()
          |> Base.encode64()

        signature = Auth.Signatures.generate_signature_v4("s3", credentials, datetime, policy)

        {:ok,
         %{
           method: "POST",
           url: config[:download_endpoint] <> "/" <> bucket,
           fields: Map.merge(fields, %{"Policy" => policy, "X-Amz-Signature" => signature})
         }}

      {:error, _reason} ->
        failure(:prepare_upload, :signing, :storage_unavailable)
    end
  end

  defp post_fields(credentials, datetime, key, content_type) do
    %{
      "key" => key,
      "Content-Type" => content_type,
      "X-Amz-Algorithm" => "AWS4-HMAC-SHA256",
      "X-Amz-Credential" => Auth.Credentials.generate_credential_v4("s3", credentials, datetime),
      "X-Amz-Date" => Auth.Utils.amz_date(datetime)
    }
  end

  @doc "Copies the inspected staging object to the client-inaccessible attachment key."
  def promote(id, etag) do
    config = Application.fetch_env!(:rinto_pmo, __MODULE__)

    headers = %{
      "x-amz-copy-source" => "/#{config[:bucket]}/#{staging_key(id)}",
      "x-amz-copy-source-if-match" => etag,
      "if-none-match" => "*",
      "x-amz-metadata-directive" => "REPLACE",
      "x-amz-meta-rinto-source-etag" => source_marker(etag),
      "content-type" => "application/octet-stream",
      "content-disposition" => "attachment",
      "cache-control" => "private, no-store"
    }

    request(:copy, object_key(id), headers, @locked_options)
  end

  @doc "Signs a short-lived GET for a validated attachment, for use outside the backend."
  @spec download_url(UUIDv7.t(), String.t()) ::
          {:ok, String.t(), pos_integer()} | {:error, atom()}
  def download_url(id, mime_type) do
    config = Application.fetch_env!(:rinto_pmo, __MODULE__)

    params = [
      {"response-cache-control", "private, no-store"},
      {"response-content-disposition", "attachment"},
      {"response-content-type", mime_type}
    ]

    case presign(:get, object_key(id), config[:download_endpoint], config, %{}, params) do
      {:ok, url} -> {:ok, url, @expires_in}
      {:error, _} -> failure(:download_url, :signing, :storage_unavailable)
    end
  end

  defp request(operation, key, headers, options) do
    config = Application.fetch_env!(:rinto_pmo, __MODULE__)
    method = if operation == :copy, do: :put, else: operation

    case presign(method, key, config[:endpoint], config, headers, []) do
      {:ok, url} ->
        options =
          options ++
            [
              url: url,
              method: method,
              headers: headers,
              redirect: false,
              retry: false,
              decode_body: false
            ] ++
            Keyword.get(config, :req_options, [])

        case http_request(options) do
          {:ok, response} ->
            result(operation, response)

          {:error, %Req.TransportError{reason: reason}}
          when reason in [:timeout, :request_timeout, :pool_timeout] ->
            failure(operation, :timeout, :storage_unavailable)

          {:error, _} ->
            failure(operation, :transport, :storage_unavailable)
        end

      {:error, _} ->
        failure(operation, :signing, :storage_unavailable)
    end
  end

  defp http_request(options) do
    Req.request(options)
  rescue
    # Req/Finch raises a RuntimeError specifically for a timed-out pool
    # checkout. Leave unrelated exceptions untouched.
    error in RuntimeError ->
      case error.message do
        "Finch was unable to provide a connection within the timeout" <> _ ->
          {:error, %Req.TransportError{reason: :pool_timeout}}

        _ ->
          reraise error, __STACKTRACE__
      end
  end

  defp presign(method, key, endpoint, config, headers, params) do
    S3Signer.presign(
      method,
      endpoint,
      "/#{config[:bucket]}/#{key}",
      credentials(config),
      @expires_in,
      headers,
      params
    )
  end

  defp credentials(config),
    do: Map.new(Keyword.take(config, [:region, :access_key_id, :secret_access_key]))

  defp object_key(id), do: "attachments/#{id}"
  defp staging_key(id), do: @staging_prefix <> id

  @doc false
  def source_marker(etag), do: Base.url_encode64(etag, padding: false)

  defp result(:get, %{status: 200, body: bytes}), do: {:ok, bytes}
  defp result(:get, %{status: 404}), do: failure(:get, 404, :enoent)

  defp result(:head, %{status: 200} = response) do
    with [size] <- Req.Response.get_header(response, "content-length"),
         {size, ""} when size > 0 <- Integer.parse(size),
         [type] <- Req.Response.get_header(response, "content-type"),
         [etag] <- Req.Response.get_header(response, "etag") do
      {:ok,
       %{
         size: size,
         content_type: type,
         etag: etag,
         source_markers: Req.Response.get_header(response, "x-amz-meta-rinto-source-etag")
       }}
    else
      _invalid -> failure(:head, :invalid_metadata, :invalid_object_metadata)
    end
  end

  defp result(:head, %{status: 404}), do: {:error, :enoent}

  # CopyObject can return HTTP 200 with an embedded S3 error. Only accept the
  # success envelope; retries never publish metadata for a failed copy.
  defp result(:copy, %{status: 200, body: body}) do
    if Regex.match?(
         ~r/\A\s*(?:<\?xml\s[^?]*\?>\s*)?<CopyObjectResult(?:\s[^>]*)?>[\s\S]*<\/CopyObjectResult>\s*\z/,
         body
       ) do
      :ok
    else
      failure(:copy, :invalid_result, :storage_failed)
    end
  end

  # A 412 can mean that a prior attempt already created the destination, or
  # that the mutable source was replaced. Resolve that ambiguity with HEAD.
  defp result(:copy, %{status: 412}), do: :precondition_failed
  defp result(:copy, %{status: 404}), do: {:error, :object_changed}

  defp result(method, %{status: status}) when method in [:put, :delete] and status in 200..299,
    do: :ok

  defp result(:delete, %{status: 404, body: body}) do
    if missing_key?(body), do: :ok, else: failure(:delete, 404, :storage_failed)
  end

  defp result(method, %{status: status}), do: failure(method, status, :storage_failed)

  # A 404 alone is ambiguous (missing bucket, proxy error, etc.). Only accept
  # the explicit S3 error code in a small, canonical XML error envelope.
  defp missing_key?(body) when is_binary(body) and byte_size(body) <= 8192 do
    Regex.match?(
      ~r"""
      \A\s*(?:<\?xml\s[^?]*\?>\s*)?<Error>\s*<Code>NoSuchKey</Code>
      (?:\s*<(Message|Key|Resource|RequestId|HostId)>[^<]*</\1>)*\s*</Error>\s*\z
      """x,
      body
    )
  end

  defp missing_key?(_body), do: false

  # Log only our operation, status, or a fixed request-failure category. The
  # raw exception/request/response can contain a signed URL or object data.
  defp failure(method, status, error) when is_integer(status) do
    Logger.warning("S3 attachment operation=#{method} http_status=#{status}")
    {:error, error}
  end

  defp failure(method, reason, error) do
    Logger.warning("S3 attachment operation=#{method} reason=#{reason}")
    {:error, error}
  end
end
