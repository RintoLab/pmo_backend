defmodule RintoPMO.Attachments.Storage do
  @moduledoc "Private attachment object access through the locked ExOss client."

  @behaviour RintoPMO.Attachments.DirectUpload

  require Logger

  alias ExOss.{Client, StorageTask, UploadCredential}
  alias ExOss.Storage, as: OSS

  @expires_in 300
  @storage_task_timeout 4_000
  @transfer_options [
    redirect: false,
    retry: false,
    decode_body: false,
    finch: [
      protocols: [:http1],
      conn_opts: [transport_opts: [timeout: 2_000]],
      pool_timeout: 2_000,
      receive_timeout: 3_000,
      request_timeout: 4_000
    ]
  ]

  # Chat snapshots use disk-backed transfers. A long transfer can exceed the
  # legacy short wall-clock budget without bypassing the idle/connection limits.
  @stream_finch Keyword.delete(@transfer_options[:finch], :request_timeout)

  @spec write(String.t(), binary(), String.t()) :: :ok | {:error, atom()}
  def write(id, bytes, mime_type), do: write_object(id, mime_type, body: bytes)

  @doc false
  def write_chat_snapshot(id, path, size, mime_type) do
    write_object(id, mime_type,
      body: File.stream!(path, 128 * 1024),
      finch: @stream_finch,
      upload_size: size
    )
  end

  @doc false
  def stage_chat_image(id, path) do
    with {:ok, url} <- signed_key_get(staging_key(id), :endpoint, []),
         {:ok, _} <- transfer(:get, url, into: File.stream!(path), finch: @stream_finch) do
      :ok
    end
  end

  defp write_object(id, mime_type, options) do
    {client, bucket} = client(:endpoint)

    # Server-owned transfer only. Storage.run/2 drops the path prefix for S3
    # tasks; the public credential API preserves it and signs the MIME header.
    with {:ok, %UploadCredential{presigned_url: url, headers: headers}} <-
           sign(:put, fn ->
             OSS.upload_credential(client, bucket, object_key(id), @expires_in,
               content_type: mime_type
             )
           end) do
      {size, options} = Keyword.pop(options, :upload_size)

      headers =
        if size, do: Map.put(headers, "content-length", Integer.to_string(size)), else: headers

      transfer(:put, url, Keyword.put(options, :headers, headers))
    end
  end

  @spec read(String.t()) :: {:ok, binary()} | {:error, atom()}
  def read(id) do
    with {:ok, url} <- signed_get(id, :endpoint, []), do: transfer(:get, url, [])
  end

  @spec delete(String.t()) :: :ok | {:error, atom() | {:unsupported_capability, atom()}}
  def delete(id), do: delete_key(object_key(id))

  @spec delete_upload(String.t()) :: :ok | {:error, atom() | {:unsupported_capability, atom()}}
  def delete_upload(id), do: delete_key(staging_key(id))

  @doc "Signs a browser PUT to the staging key, using the chat image upload contract."
  @spec chat_image_upload_grant(String.t(), String.t(), pos_integer()) ::
          {:ok, %{method: String.t(), url: String.t(), headers: %{String.t() => String.t()}}}
          | {:error, :storage_unavailable}
  def chat_image_upload_grant(id, mime_type, expires_in) do
    {client, bucket} = client(:download_endpoint)

    with {:ok, %UploadCredential{presigned_url: url, headers: headers}} <-
           sign(:put, fn ->
             OSS.upload_credential(client, bucket, staging_key(id), expires_in,
               content_type: mime_type
             )
           end) do
      {:ok, %{method: "PUT", url: url, headers: headers}}
    end
  end

  @impl true
  def prepare_upload(id, type, deadline) do
    {backend, bucket} = client(:endpoint)

    # Don't issue a grant that cannot be bound on this SDK route.
    with :ok <- copy_route(backend, bucket),
         {client, ^bucket} = client(:download_endpoint),
         ttl when ttl > 0 <-
           DateTime.diff(deadline, DateTime.truncate(DateTime.utc_now(), :second)),
         {:ok, %UploadCredential{presigned_url: url, headers: headers}} <-
           sign(:prepare_upload, fn ->
             OSS.upload_credential(client, bucket, staging_key(id), ttl,
               content_type: type,
               headers: %{"if-none-match" => "*"}
             )
           end) do
      {:ok, %{method: "PUT", url: url, headers: headers}}
    else
      ttl when is_integer(ttl) -> {:error, :storage_unavailable}
      error -> error
    end
  end

  @impl true
  def inspect_upload(id), do: inspect_object(staging_key(id))

  @impl true
  def promote(id, %{size: size, identity: identity}) do
    {client, bucket} = client(:endpoint)

    with :ok <- copy_route(client, bucket) do
      destination = object_key(id)
      marker = Base.encode16(:crypto.hash(:sha256, identity), case: :lower)

      task = %StorageTask{
        source: {:cloud, bucket, staging_key(id)},
        target: {:cloud, bucket, destination},
        opts: [
          headers: %{
            "x-amz-copy-source-if-match" => identity,
            "if-none-match" => "*",
            "x-amz-metadata-directive" => "REPLACE",
            "x-amz-meta-rinto-source-etag" => marker,
            "content-type" => "application/octet-stream",
            "content-disposition" => "attachment",
            "cache-control" => "private, no-store"
          }
        ]
      }

      case run_storage_task(client, task) do
        {:ok, ^destination} ->
          verify_copy(destination, size, marker)

        {:error, {:http_error, status, _}} when status in [409, 412] ->
          verify_copy(destination, size, marker)

        {:error, {:http_error, status, _}} when status in [405, 501] ->
          failure(:copy, status, {:unsupported_capability, :conditional_copy})

        {:error, :timeout} ->
          failure(:copy, :timeout, :storage_unavailable)

        {:error, _} ->
          failure(:copy, :storage_failed, :storage_failed)
      end
    end
  end

  # The current conditional COPY sends S3 headers, not native OSS headers.
  defp copy_route(%{provider: :aliyun}, _bucket),
    do: {:error, {:unsupported_capability, :s3_conditional_copy}}

  defp copy_route(client, bucket) do
    case s3_task_route(client, bucket,
           prefix: :copy_with_endpoint_prefix,
           virtual: :copy_with_virtual_addressing,
           endpoint: :copy_with_explicit_endpoint
         ) do
      :ok -> :ok
      {:error, capability} -> {:error, {:unsupported_capability, capability}}
    end
  end

  defp verify_copy(destination, size, marker) do
    case inspect_object(destination) do
      {:ok, %{size: ^size, content_type: "application/octet-stream", source_marker: ^marker}} ->
        :ok

      {:ok, _mismatch} ->
        {:error, :object_changed}

      {:error, :enoent} ->
        {:error, :object_changed}

      error ->
        error
    end
  end

  # metadata/3 discards the ETag and copy provenance. Read a signed one-byte
  # range through the public GET API instead. Never buffer a full file if the
  # provider ignores Range, and don't trust a client-supplied ETag.
  defp inspect_object(key) do
    {client, bucket} = client(:endpoint)
    range = %{"range" => "bytes=0-0"}

    with {:ok, url} <-
           sign(:inspect, fn ->
             OSS.authorize_download_url(client, bucket, key, @expires_in, headers: range)
           end) do
      options = [headers: range, into: fn {:data, _chunk}, acc -> {:halt, acc} end]

      case request(:get, url, options) do
        {:ok, %{status: 206} = response} ->
          range_metadata(response)

        {:ok, %{status: 404}} ->
          {:error, :enoent}

        {:ok, %{status: status}} when status in [200, 501] ->
          {:error, {:unsupported_capability, :ranged_object_inspection}}

        {:ok, %{status: 416}} ->
          {:error, :invalid_object_metadata}

        {:ok, %{status: status}} ->
          failure(:inspect, status, :storage_failed)

        {:error, reason} ->
          transport_failure(:inspect, reason)
      end
    end
  end

  defp range_metadata(response) do
    with ["bytes 0-0/" <> total] <- Req.Response.get_header(response, "content-range"),
         {size, ""} when size > 0 <- Integer.parse(total),
         [etag] when etag != "" <- Req.Response.get_header(response, "etag"),
         [type] <- Req.Response.get_header(response, "content-type") do
      marker = List.first(Req.Response.get_header(response, "x-amz-meta-rinto-source-etag"))
      {:ok, %{size: size, content_type: type, identity: etag, source_marker: marker}}
    else
      _invalid -> {:error, :invalid_object_metadata}
    end
  end

  @doc "Signs a short-lived GET for a validated attachment, on the caller-facing endpoint."
  @spec download_url(String.t(), String.t()) ::
          {:ok, String.t(), pos_integer()} | {:error, atom()}
  def download_url(id, mime_type) do
    params = [
      {"response-cache-control", "private, no-store"},
      {"response-content-disposition", "attachment"},
      {"response-content-type", mime_type}
    ]

    with {:ok, url} <- signed_get(id, :download_endpoint, params), do: {:ok, url, @expires_in}
  end

  defp signed_get(id, endpoint, params), do: signed_key_get(object_key(id), endpoint, params)

  defp signed_key_get(key, endpoint, params) do
    {client, bucket} = client(endpoint)

    sign(:get, fn ->
      OSS.authorize_download_url(client, bucket, key, @expires_in, query_params: params)
    end)
  end

  # Locked ExOss presigners match on {:ok, url}; convert a failed signature to
  # the existing storage error without returning credentials or config details.
  defp sign(operation, authorize) do
    {:ok, authorize.()}
  rescue
    e in MatchError ->
      case e.term do
        {:error, _} -> failure(operation, :signing, :storage_unavailable)
        _ -> reraise e, __STACKTRACE__
      end
  end

  defp client(endpoint) do
    config = Application.fetch_env!(:rinto_pmo, __MODULE__)

    options =
      config
      |> Keyword.take([:region, :access_key_id, :secret_access_key, :bucket])
      |> Keyword.merge(
        provider: Keyword.get(config, :provider, :custom),
        endpoint: Keyword.fetch!(config, endpoint),
        bucket_addressing: Keyword.get(config, :bucket_addressing, :path),
        endpoint_mode: Keyword.get(config, :endpoint_mode, :service),
        cdn_upload: false,
        cdn_download: false
      )

    {Client.new(options), Keyword.fetch!(config, :bucket)}
  end

  defp transfer(method, url, options) do
    transfer_result(method, request(method, url, options))
  end

  defp request(method, url, options) do
    req_options = Application.get_env(:rinto_pmo, __MODULE__, [])[:req_options] || []

    options =
      req_options
      |> Keyword.merge(@transfer_options)
      |> Keyword.merge(options)
      |> Keyword.merge(method: method, url: url)

    Req.request(options)
  rescue
    e in RuntimeError ->
      case e.message do
        "Finch was unable to provide a connection within the timeout" <> _ ->
          {:error, %Req.TransportError{reason: :pool_timeout}}

        _ ->
          reraise e, __STACKTRACE__
      end
  end

  defp transfer_result(:get, {:ok, %{status: 200, body: bytes}}), do: {:ok, bytes}
  defp transfer_result(:put, {:ok, %{status: status}}) when status in 200..299, do: :ok
  defp transfer_result(:get, {:ok, %{status: 404}}), do: failure(:get, 404, :enoent)

  defp transfer_result(method, {:ok, %{status: status}}),
    do: failure(method, status, :storage_failed)

  defp transfer_result(method, {:error, reason}), do: transport_failure(method, reason)

  defp delete_key(key) do
    {client, bucket} = client(:endpoint)

    case delete_route(client, bucket) do
      :ok -> run_delete(client, bucket, key)
      {:error, capability} -> failure(:delete, capability, {:unsupported_capability, capability})
    end
  end

  # Native OSS resolves the bucket at the host and validates an origin-only
  # endpoint. In the S3 branch, run/2 drops prefixes, always builds a bucket
  # path, and can replace an explicit endpoint with an inferred one.
  defp delete_route(%{provider: :aliyun}, _bucket), do: :ok

  defp delete_route(client, bucket) do
    s3_task_route(client, bucket,
      prefix: :delete_with_endpoint_prefix,
      virtual: :delete_with_virtual_addressing,
      endpoint: :delete_with_explicit_endpoint
    )
  end

  defp s3_task_route(client, bucket, errors) do
    cond do
      URI.parse(client.endpoint).path not in [nil, "", "/"] ->
        {:error, errors[:prefix]}

      client.bucket_addressing != :path ->
        {:error, errors[:virtual]}

      OSS.attach_endpoint(client, bucket).endpoint != client.endpoint ->
        {:error, errors[:endpoint]}

      true ->
        :ok
    end
  end

  defp run_delete(client, bucket, key) do
    case run_storage_task(client, %StorageTask{source: {:cloud, bucket, key}}) do
      {:error, :timeout} -> failure(:delete, :timeout, :storage_unavailable)
      result -> delete_result(result)
    end
  end

  defp run_storage_task(client, storage_task) do
    task =
      Task.async(fn ->
        # ExAws can retry and log its request on transport errors. Bound the
        # whole call under the row lock; log only the classified result here.
        Logger.put_process_level(self(), :none)
        OSS.run(client, storage_task)
      end)

    case Task.yield(task, @storage_task_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, :timeout}
    end
  end

  defp delete_result({:ok, nil}), do: :ok

  defp delete_result({:error, {:http_error, 404, %{body: body}}}) do
    if missing_key?(body), do: :ok, else: failure(:delete, 404, :storage_failed)
  end

  defp delete_result({:error, {:http_error, status, _}}),
    do: failure(:delete, status, :storage_failed)

  # Native OSS exposes a Code extracted from anywhere in the response XML,
  # not a verified error envelope. Let successful immediate deletes converge
  # but do not treat an unverified native 404 as proof of object absence.
  defp delete_result({:error, {:oss_error, %{status_code: status}}}),
    do: failure(:delete, status, :storage_failed)

  defp delete_result({:error, %Req.TransportError{} = reason}),
    do: transport_failure(:delete, reason)

  defp delete_result({:error, _}), do: failure(:delete, :unexpected_result, :storage_failed)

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

  defp missing_key?(_), do: false

  defp transport_failure(operation, %Req.TransportError{reason: reason})
       when reason in [:timeout, :request_timeout, :pool_timeout],
       do: failure(operation, :timeout, :storage_unavailable)

  defp transport_failure(operation, _), do: failure(operation, :transport, :storage_unavailable)

  defp failure(operation, status, error) when is_integer(status) do
    Logger.warning("S3 attachment operation=#{operation} http_status=#{status}")
    {:error, error}
  end

  defp failure(operation, reason, error) do
    Logger.warning("S3 attachment operation=#{operation} reason=#{reason}")
    {:error, error}
  end

  defp staging_key(id), do: "attachment-uploads/#{id}"
  defp object_key(id), do: "attachments/#{id}"
end
