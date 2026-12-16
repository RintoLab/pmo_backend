defmodule RintoPMOWeb.MCP.DocumentEditTools do
  @moduledoc false
  alias RintoPMO.Documents.WorkingCopies
  alias RintoPMO.{Repo, Utils}
  alias RintoPMOWeb.MCP.{Caller, Reply, ResourceDetails, Schema, Tool}
  alias RintoPMOWeb.V1.DocumentContentJSON

  @document %{"document_id" => Schema.uuid("Document ID")}
  @proposal Map.put(@document, "proposal_id", Schema.uuid("Proposal UUID"))
  @block_op Schema.object(
              %{
                "op" => Schema.enum("Operation", ~w(insert_after update delete move_after)),
                "block_id" => Schema.uuid("Block ID (optional only for insert)"),
                "after_block_id" =>
                  Schema.nullable(Schema.uuid("Predecessor, or null for the beginning")),
                "content" => Schema.string("Markdown block for an insert or update")
              },
              ["op"]
            )

  def tools do
    [
      Tool.new("document-show", &__MODULE__.show/2,
        title: "Read document metadata and indexes",
        description:
          "Returns metadata, applicable direct labels, revision summaries and current actor working-copy summaries without bodies.",
        input_schema: Schema.object(@document, ["document_id"]),
        annotations: Tool.read_only()
      ),
      Tool.new("document-get_content", &__MODULE__.get_content/2,
        title: "Read document content",
        description:
          "Defaults to the published head. Select revision_id for history, or working_copy for current working copies, optionally filtered by actor_id or me.",
        input_schema:
          Schema.object(
            Map.merge(@document, %{
              "revision_id" => Schema.uuid("Read this published revision instead of the head"),
              "working_copy" =>
                Schema.boolean("Read working copies instead of published content"),
              "actor_id" => Schema.string("Filter working copies by actor UUID or me"),
              "with_block_ids" => Schema.boolean("Add stable block ID labels to Markdown")
            }),
            ["document_id"]
          ),
        annotations: Tool.read_only()
      ),
      Tool.new("document-update_content", &__MODULE__.update_content/2,
        title: "Update document content",
        description:
          "Send title, block_ops, or both. Draft publishes directly; formal saves only your working copy. Use the actual base_revision_id and, for subsequent formal saves, the working_copy_version you read.",
        input_schema:
          Schema.object(
            Map.merge(@document, %{
              "base_revision_id" => Schema.uuid("The published revision you actually read"),
              "title" => Schema.string("New title when changing it"),
              "block_ops" => Schema.array("Operations on stable block IDs", @block_op),
              "working_copy_version" =>
                Schema.integer("Formal copy version; omit only for the initial version 0",
                  minimum: 0
                ),
              "change_summary" => Schema.string("Draft publication summary"),
              "resolve_pending_ids" =>
                Schema.array(
                  "Formal pending items explicitly handled",
                  Schema.uuid("Pending item ID")
                )
            }),
            ~w(document_id base_revision_id)
          )
      ),
      Tool.new("document-list_proposals", &__MODULE__.list_proposals/2,
        title: "Review current net changes",
        description:
          "Returns individual formal diffs, their UUIDs and conflicts. Optionally filter by actor. Draft has no proposals.",
        input_schema:
          Schema.object(Map.put(@document, "actor_id", Schema.uuid("Filter by author")), [
            "document_id"
          ]),
        annotations: Tool.read_only()
      ),
      Tool.new("document-get_proposal", &__MODULE__.get_proposal/2,
        title: "Read an individual proposal",
        description:
          "Read a provisional diff or pinned snapshot. Refresh the list if its ID has expired.",
        input_schema: Schema.object(@proposal, ~w(document_id proposal_id)),
        annotations: Tool.read_only()
      ),
      Tool.new("document-pin_proposal", &__MODULE__.pin_proposal/2,
        title: "Pin a diff for external citation",
        description:
          "Returns a durable rinto:// URI preserving the original UUID. PMO writes and chat automatically pin cited proposals.",
        input_schema: Schema.object(@proposal, ~w(document_id proposal_id))
      )
    ]
  end

  def show(%{"document_id" => id}, _ctx) do
    # Keep describe's shared head lock until the direct bindings have been read.
    Reply.run(fn -> Repo.transact(fn -> describe(id) end) end)
  end

  defp describe(id) do
    with {:ok, description} <- documents().describe(document(id)) do
      ResourceDetails.with_document_labels(
        description.document,
        DocumentContentJSON.description(description)
      )
    end
  end

  def get_content(%{"document_id" => id} = attrs, ctx) do
    Reply.run(fn ->
      with {:ok, content} <- documents().read_content(document(id), Caller.actor(ctx), attrs) do
        {:ok, DocumentContentJSON.content(content, Map.get(attrs, "with_block_ids", false))}
      end
    end)
  end

  def update_content(%{"document_id" => id} = attrs, ctx) do
    Reply.run(fn ->
      with {:ok, updated} <- documents().update_content(document(id), Caller.actor(ctx), attrs) do
        {:ok, DocumentContentJSON.updated(updated)}
      end
    end)
  end

  def list_proposals(%{"document_id" => id} = attrs, _ctx) do
    Reply.run(fn ->
      with {:ok, filter} <- WorkingCopies.filter(attrs) do
        WorkingCopies.review(document(id), filter)
      end
    end)
  end

  def get_proposal(%{"document_id" => id, "proposal_id" => proposal_id}, _ctx),
    do: Reply.run(fn -> WorkingCopies.show(document(id), proposal_id) end)

  def pin_proposal(%{"document_id" => id, "proposal_id" => proposal_id}, _ctx),
    do: Reply.run(fn -> WorkingCopies.pin(document(id), proposal_id) end)

  defp document(id), do: documents().get_document!(id)
  defp documents, do: Utils.module(:documents)
end
