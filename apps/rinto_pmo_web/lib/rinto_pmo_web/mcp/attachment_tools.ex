defmodule RintoPMOWeb.MCP.AttachmentTools do
  @moduledoc "Prepare direct uploads and exchange durable attachment references for temporary downloads."

  alias RintoPMO.{Attachments, References, Utils}
  alias RintoPMO.References.Reference
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}
  alias RintoPMOWeb.V1.AttachmentJSON

  @doc false
  def register(server), do: Tool.register(server, tools())

  @doc false
  def tools do
    [
      Tool.new("attachment-prepare_upload", &__MODULE__.prepare_upload/2,
        title: "Prepare a direct attachment upload",
        description:
          "Returns a durable attachment URI, a single-object POST form and two deadlines. " <>
            "Send every returned field unchanged in a multipart POST, then the binary file part last. " <>
            "Uploading alone does not bind the attachment; save the returned URI in supported PMO content. " <>
            "Keep the POST credentials private.",
        input_schema:
          Schema.object(
            %{
              "content_type" =>
                Schema.string("Declared MIME type; use application/octet-stream if unknown."),
              "filename" => Schema.string("Optional original filename (metadata only).")
            },
            ["content_type"]
          )
      ),
      Tool.new("attachment-get_download_url", &__MODULE__.get_download_url/2,
        title: "Get a temporary attachment download URL",
        description:
          "Exchanges a bound rinto://attachment/ URI for a read-only GET URL and its lifetime " <>
            "in seconds. Anyone holding the resulting URL can use it until expiry; keep it private.",
        input_schema:
          Schema.object(
            %{"uri" => Schema.string("The durable rinto://attachment/<res_key> URI.")},
            ["uri"]
          ),
        annotations: Tool.read_only()
      ),
      Tool.new("attachment_upload", &__MODULE__.upload/2,
        title: "Upload an image attachment",
        description:
          "Stores a PNG, JPEG, GIF or WebP image and returns its metadata and durable " <>
            "rinto://attachment/ URI. Use that URI in documents, not a temporary download URL.",
        input_schema:
          Schema.object(
            %{
              "content_base64" => Schema.string("Standard padded base64 of the image bytes."),
              "filename" => Schema.string("Optional original filename (metadata only).")
            },
            ["content_base64"]
          )
      ),
      Tool.new("attachment_download_url", &__MODULE__.download_url/2,
        title: "Get a temporary attachment download URL",
        description:
          "Exchanges a rinto://attachment/ URI for a read-only GET URL and its lifetime in " <>
            "seconds. Anyone holding the resulting URL can use it until expiry; keep it private.",
        input_schema:
          Schema.object(
            %{"uri" => Schema.string("The durable rinto://attachment/<id> URI.")},
            ["uri"]
          ),
        annotations: Tool.read_only()
      )
    ]
  end

  @doc false
  def prepare_upload(%{"content_type" => content_type} = args, ctx) do
    Reply.run(fn ->
      attrs = %{
        actor_id: Caller.actor(ctx).id,
        content_type: content_type,
        filename: args["filename"]
      }

      case Attachments.prepare_upload(attrs) do
        {:ok, prepared} ->
          {:ok,
           %{
             res_key: prepared.res_key,
             uri: prepared.uri,
             upload: prepared.upload,
             upload_expires_at: DateTime.to_iso8601(prepared.upload_expires_at),
             bind_expires_at: DateTime.to_iso8601(prepared.bind_expires_at)
           }}

        {:error, {:unsupported_capability, capability}} ->
          {:error, :storage_unavailable,
           %{reason: "unsupported_capability", capability: capability}}

        error ->
          error
      end
    end)
  end

  @doc false
  def get_download_url(%{"uri" => uri}, _ctx) do
    Reply.run(fn ->
      with {:ok, url, expires_in} <- Attachments.download_url(uri) do
        {:ok, %{url: url, expires_in: expires_in}}
      end
    end)
  end

  @doc false
  def upload(%{"content_base64" => content} = args, ctx) do
    Reply.run(fn ->
      with {:ok, bytes} <- decode_image(content),
           {:ok, attachment} <- attachments().create_attachment(upload_attrs(bytes, args, ctx)) do
        uri = References.to_uri(%Reference{type: "attachment", key: attachment.id})

        {:ok, %{uri: uri, attachment: Reply.as_json(AttachmentJSON.data(attachment))}}
      end
    end)
  end

  @doc false
  def download_url(%{"uri" => uri}, _ctx) do
    Reply.run(fn ->
      with {:ok, id} <- attachment_id(uri),
           attachment = attachments().get_attachment!(id),
           {:ok, url, expires_in} <- attachments().download_url(attachment) do
        {:ok, %{url: url, expires_in: expires_in}}
      end
    end)
  end

  defp attachment_id(uri) do
    case References.parse(uri) do
      {:ok, %Reference{type: "attachment", key: id}} -> {:ok, id}
      _invalid -> {:error, :bad_request, %{"uri" => ["must be a rinto://attachment/<id> URI"]}}
    end
  end

  defp decode_image(content) do
    limit = Attachments.max_bytes()

    if byte_size(content) > 4 * div(limit + 2, 3) do
      {:error, :image_too_large, %{"limit" => limit}}
    else
      case Base.decode64(content) do
        {:ok, bytes} -> {:ok, bytes}
        :error -> {:error, :bad_request, %{"content_base64" => ["is not valid base64"]}}
      end
    end
  end

  defp upload_attrs(bytes, args, ctx) do
    %{actor_id: Caller.actor(ctx).id, content: bytes, filename: args["filename"]}
  end

  defp attachments, do: Utils.module(:attachments)
end
