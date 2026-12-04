defmodule RintoPMO.Attachments.Storage do
  @moduledoc "Stores validated attachment bytes in a private, path-style S3 bucket."

  alias ExOss.Storage.S3Signer

  def write(id, bytes), do: request(:put, id, body: bytes)
  def read(id), do: request(:get, id, [])
  def delete(id), do: request(:delete, id, [])

  defp request(method, id, options) do
    config = Application.fetch_env!(:rinto_pmo, __MODULE__)
    path = "/#{config[:bucket]}/attachments/#{id}"
    credentials = Map.new(Keyword.take(config, [:region, :access_key_id, :secret_access_key]))

    # Keep signed URLs inside the backend. Never return them in errors or follow redirects.
    with {:ok, url} <-
           S3Signer.presign(method, config[:endpoint], path, credentials, 300, %{}),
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

  defp result(:get, %{status: 200, body: bytes}), do: {:ok, bytes}
  defp result(:get, %{status: 404}), do: {:error, :enoent}

  defp result(method, %{status: status}) when method in [:put, :delete] and status in 200..299,
    do: :ok

  defp result(_, _), do: {:error, :storage_failed}
end
