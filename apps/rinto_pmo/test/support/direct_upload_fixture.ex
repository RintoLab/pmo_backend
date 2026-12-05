defmodule RintoPMO.DirectUploadFixture do
  @moduledoc false

  @behaviour RintoPMO.Attachments.DirectUpload

  alias RintoPMO.Attachments.Storage

  @impl true
  def prepare_upload(key, type, _max_bytes, _now, _deadline) do
    {:ok,
     %{
       method: "POST",
       url: "https://fixture.example.test/",
       fields: %{"key" => "attachment-uploads/#{key}", "Content-Type" => type}
     }}
  end

  @impl true
  def inspect_upload(key) do
    response = request(:head, "attachment-uploads", key)

    case response.status do
      200 -> {:ok, metadata(response)}
      404 -> {:error, :enoent}
      _ -> {:error, :storage_failed}
    end
  end

  @impl true
  def promote(key, inspected) do
    response = request(:put, "attachments", key, [{"x-fixture-identity", inspected.identity}])

    case response do
      %{status: 200, body: ""} -> verify(key, inspected)
      %{status: 412} -> verify(key, inspected)
      _ -> {:error, :storage_failed}
    end
  end

  defp verify(key, %{size: size, identity: identity}) do
    response = request(:head, "attachments", key)

    with 200 <- response.status,
         %{size: ^size, content_type: "application/octet-stream"} <- metadata(response),
         [^identity] <- Req.Response.get_header(response, "x-fixture-source") do
      :ok
    else
      _ -> {:error, :object_changed}
    end
  end

  defp metadata(response) do
    [size] = Req.Response.get_header(response, "content-length")
    [type] = Req.Response.get_header(response, "content-type")
    [identity] = Req.Response.get_header(response, "etag")
    %{size: String.to_integer(size), content_type: type, identity: identity}
  end

  defp request(method, prefix, key, headers \\ []) do
    Req.request!(
      url: "https://fixture.example.test/test-bucket/#{prefix}/#{key}",
      method: method,
      headers: headers,
      plug: {Req.Test, Storage},
      retry: false
    )
  end
end
