defmodule RintoPMO.Attachments.Storage do
  @moduledoc "Private attachment object access through the locked ExOss client."

  @behaviour RintoPMO.Attachments.DirectUpload

  require Logger

  alias ExOss.{Client, StorageTask, UploadCredential}
  alias ExOss.Storage, as: OSS

  @expires_in 300
  @delete_timeout 4_000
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

  @doc "Signs a browser PUT to the staging key, without the generic size-limited POST contract."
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

  # PUT credentials are not the existing bounded POST contract. A normal
  # copy and metadata/3 also cannot prove an immutable, checked promotion.
  @impl true
  def prepare_upload(_id, _type, _max_bytes, _now, _deadline),
    do: {:error, {:unsupported_capability, :size_limited_post}}

  @impl true
  def inspect_upload(_id), do: {:error, {:unsupported_capability, :conditional_promotion}}

  @impl true
  def promote(_id, _checked_object),
    do: {:error, {:unsupported_capability, :conditional_promotion}}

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
    req_options = Application.get_env(:rinto_pmo, __MODULE__, [])[:req_options] || []

    options =
      req_options
      |> Keyword.merge(@transfer_options)
      |> Keyword.merge(options)
      |> Keyword.merge(method: method, url: url)

    transfer_result(method, Req.request(options))
  rescue
    e in RuntimeError ->
      case e.message do
        "Finch was unable to provide a connection within the timeout" <> _ ->
          failure(method, :timeout, :storage_unavailable)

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
    cond do
      URI.parse(client.endpoint).path not in [nil, "", "/"] ->
        {:error, :delete_with_endpoint_prefix}

      client.bucket_addressing != :path ->
        {:error, :delete_with_virtual_addressing}

      OSS.attach_endpoint(client, bucket).endpoint != client.endpoint ->
        {:error, :delete_with_explicit_endpoint}

      true ->
        :ok
    end
  end

  defp run_delete(client, bucket, key) do
    task =
      Task.async(fn ->
        # ExAws can retry and log its request on transport errors. Bound the
        # whole call under the row lock; log only the classified result here.
        Logger.put_process_level(self(), :none)
        OSS.run(client, %StorageTask{source: {:cloud, bucket, key}})
      end)

    case Task.yield(task, @delete_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> delete_result(result)
      nil -> failure(:delete, :timeout, :storage_unavailable)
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
