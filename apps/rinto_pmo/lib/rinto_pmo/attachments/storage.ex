defmodule RintoPMO.Attachments.Storage do
  @moduledoc "Stores validated attachment bytes in a private, path-style S3 bucket."

  require Logger

  alias ExOss.Storage.S3Signer

  @expires_in 300
  # DELETE runs while a database transaction holds the attachment row. Bound
  # pool checkout, connect, inactivity and the whole HTTP/1 response, with no retries.
  @delete_options [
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
    request(:put, id, %{"content-type" => mime_type}, body: bytes)
  end

  def read(id), do: request(:get, id, %{}, [])
  def delete(id), do: request(:delete, id, %{}, @delete_options)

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

    case presign(:get, id, config[:download_endpoint], config, %{}, params) do
      {:ok, url} -> {:ok, url, @expires_in}
      {:error, _} -> failure(:download_url, :signing, :storage_unavailable)
    end
  end

  defp request(method, id, headers, options) do
    config = Application.fetch_env!(:rinto_pmo, __MODULE__)

    case presign(method, id, config[:endpoint], config, headers, []) do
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
            result(method, response)

          {:error, %Req.TransportError{reason: reason}}
          when reason in [:timeout, :request_timeout, :pool_timeout] ->
            failure(method, :timeout, :storage_unavailable)

          {:error, _} ->
            failure(method, :transport, :storage_unavailable)
        end

      {:error, _} ->
        failure(method, :signing, :storage_unavailable)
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

  defp presign(method, id, endpoint, config, headers, params) do
    path = "/#{config[:bucket]}/attachments/#{id}"
    credentials = Map.new(Keyword.take(config, [:region, :access_key_id, :secret_access_key]))
    S3Signer.presign(method, endpoint, path, credentials, @expires_in, headers, params)
  end

  defp result(:get, %{status: 200, body: bytes}), do: {:ok, bytes}
  defp result(:get, %{status: 404}), do: failure(:get, 404, :enoent)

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
