defmodule RintoPMOWeb.MCP.AttachmentTools do
  @moduledoc "Prepare direct uploads and exchange durable attachment references for temporary downloads."

  alias RintoPMO.{Attachments, References}
  alias RintoPMOWeb.DraftBookAttachment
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
            "in seconds. For a dedicated business attachment, provide its exact target and location. " <>
            "Its return URL requires the same MCP credential and is not a public signed URL.",
        input_schema:
          Schema.object(
            %{
              "uri" => Schema.string("The durable rinto://attachment/<res_key> URI."),
              "target" => target_schema()
            },
            ["uri"]
          ),
        annotations: Tool.read_only()
      )
    ]
  end

  defp target_schema do
    location = %{
      "annotation_id" => Schema.uuid("Root discussion, if this location is a discussion"),
      "reply_id" => Schema.uuid("Reply, if the attachment appears in a reply")
    }

    %{
      "oneOf" => [
        Schema.object(
          Map.merge(location, %{
            "source" => Schema.enum("Business source", ["draft_book_item"]),
            "draft_book_id" => Schema.uuid("Parent book"),
            "document_id" => Schema.uuid("Book item"),
            "revision_id" => Schema.uuid("Exact book revision")
          }),
          ~w(source draft_book_id document_id revision_id)
        ),
        Schema.object(
          Map.merge(location, %{
            "source" => Schema.enum("Business source", ["requirement_body"]),
            "id" => Schema.uuid("Requirement ID"),
            "body_revision_id" => Schema.uuid("Exact requirement body version")
          }),
          ~w(source id body_revision_id)
        ),
        Schema.object(
          Map.merge(location, %{
            "source" => Schema.enum("Knowledge source", ~w(fact habit)),
            "id" => Schema.uuid("Fact or Habit ID"),
            "revision_id" => Schema.uuid("Exact business revision")
          }),
          ~w(source id revision_id)
        )
      ]
    }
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
  def get_download_url(%{"uri" => uri, "target" => target}, ctx) do
    Reply.run(fn ->
      with {:ok, %References.Reference{type: "attachment", key: key}} <- References.parse(uri),
           true <- is_nil(target["reply_id"]) or is_binary(target["annotation_id"]) do
        dedicated_url(ctx, target, key)
      else
        _ -> {:error, :bad_request}
      end
    end)
  end

  def get_download_url(%{"uri" => uri}, _ctx) do
    Reply.run(fn ->
      with {:ok, url, expires_in} <- Attachments.download_url(uri) do
        {:ok, %{url: url, expires_in: expires_in}}
      end
    end)
  end

  defp dedicated_url(ctx, target, key) do
    where =
      case target["source"] do
        "requirement_body" ->
          {:requirement, target["id"], target["body_revision_id"]}

        "draft_book_item" ->
          {target["draft_book_id"], target["document_id"], target["revision_id"]}

        "fact" ->
          {:fact, target["id"], target["revision_id"]}

        "habit" ->
          {:habit, target["id"], target["revision_id"]}
      end

    with {:ok, response} <-
           DraftBookAttachment.grant(ctx, where, target["annotation_id"], target["reply_id"], key),
         do: {:ok, Reply.as_json(response)}
  end
end
