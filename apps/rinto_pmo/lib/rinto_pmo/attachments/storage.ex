defmodule RintoPMO.Attachments.Storage do
  @moduledoc "Stores validated attachment bytes in a private, path-style S3 bucket."

  alias ExOss.Storage.S3Signer

  @expires_in 300

  def write(id, bytes), do: request(:put, id, body: bytes)
  def read(id), do: request(:get, id, [])
  def delete(id), do: request(:delete, id, [])

  @doc "Signs a short-lived GET for a validated attachment, for use outside the backend."
  @spec download_url(UUIDv7.t(), String.t()) ::
          {:ok, String.t(), pos_integer()} | {:error, atom()}
  def download_url(id, mime_type) do
    config = Application.fetch_env!(:rinto_pmo, __MODULE__)

    endpoint =
      case config[:download_endpoint] do
        unset when unset in [nil, ""] -> config[:endpoint]
        endpoint -> endpoint
      end

    params = [
      {"response-cache-control", "private, no-store"},
      {"response-content-disposition", "attachment"},
      {"response-content-type", mime_type}
    ]

    case presign(:get, id, endpoint, config, params) do
      {:ok, url} -> {:ok, url, @expires_in}
      {:error, _} -> {:error, :storage_unavailable}
    end
  end

  defp request(method, id, options) do
    config = Application.fetch_env!(:rinto_pmo, __MODULE__)

    # Never return internal signed URLs in errors or follow redirects.
    with {:ok, url} <- presign(method, id, config[:endpoint], config, []),
         {:ok, response} <-
           Req.request(
             options ++
               [url: url, method: method, redirect: false, retry: false, decode_body: false] ++
               Keyword.get(config, :req_options, [])
           ) do
      result(method, response)
    else
      {:error, _} -> {:error, :storage_unavailable}
    end
  end

  defp presign(method, id, endpoint, config, params) do
    path = "/#{config[:bucket]}/attachments/#{id}"
    credentials = Map.new(Keyword.take(config, [:region, :access_key_id, :secret_access_key]))
    S3Signer.presign(method, endpoint, path, credentials, @expires_in, %{}, params)
  end

  defp result(:get, %{status: 200, body: bytes}), do: {:ok, bytes}
  defp result(:get, %{status: 404}), do: {:error, :enoent}

  defp result(method, %{status: status}) when method in [:put, :delete] and status in 200..299,
    do: :ok

  defp result(_, _), do: {:error, :storage_failed}
end
