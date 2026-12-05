defmodule RintoPMOWeb.MCP.AttachmentTools do
  @moduledoc "Prepare direct uploads and exchange durable attachment references for temporary downloads."

  alias RintoPMO.Attachments
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  @doc false
  def register(server), do: Tool.register(server, tools())

  @doc false
  def tools do
    [
      Tool.new("attachment-prepare_upload", &__MODULE__.prepare_upload/2,
        title: "Prepare a direct attachment upload",
        description:
          "Returns a durable attachment URI, instructions for uploading one object and two deadlines. " <>
            "Use the returned upload method and send any required fields or headers unchanged. " <>
            "Uploading alone does not bind the attachment; save the returned URI in supported PMO content. " <>
            "Keep the upload credentials private.",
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
end
