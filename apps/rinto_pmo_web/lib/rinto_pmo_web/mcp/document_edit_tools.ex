defmodule RintoPMOWeb.MCP.DocumentEditTools do
  @moduledoc false
  alias RintoPMO.Documents.{BlockOps, WorkingCopies}
  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}
  alias RintoPMOWeb.V1.DocumentRevisionJSON

  @document %{"document_id" => Schema.uuid("Document ID")}
  @proposal Map.put(@document, "proposal_id", Schema.uuid("Calculated proposal UUID"))
  @edit Map.merge(@document, %{
          "base_revision_id" => Schema.uuid("The exact published revision you read"),
          "title" => Schema.string("Optional new title"),
          "block_ops" =>
            Schema.array(
              "Operations on stable block IDs",
              Schema.object(
                %{
                  "op" => Schema.enum("Operation", ~w(insert_after update delete move_after)),
                  "block_id" => Schema.uuid("Block ID (optional only for insert)"),
                  "after_block_id" =>
                    Schema.nullable(Schema.uuid("Predecessor, or null for the beginning")),
                  "content" => Schema.string("Nonempty Markdown block for an insert or update")
                },
                ["op"]
              )
            )
        })

  def tools do
    [
      Tool.new("doc_publish_draft", &__MODULE__.publish_draft/2,
        title: "Publish a draft document revision",
        description:
          "Draft only. On stale_document read the new revision and rebase; do not replay blindly.",
        input_schema:
          Schema.object(
            Map.put(@edit, "change_summary", Schema.string("Revision summary")),
            ~w(document_id base_revision_id)
          )
      ),
      Tool.new("doc_working_copy", &__MODULE__.working_copy/2,
        title: "Read my formal document working copy",
        description:
          "Reads your working body and version. With no saved copy, version is zero; use it when saving.",
        input_schema: Schema.object(@document, ["document_id"]),
        annotations: Tool.read_only()
      ),
      Tool.new("doc_save_working_copy", &__MODULE__.save_working_copy/2,
        title: "Save my formal document working copy",
        description:
          "Apply ops to your full working body at the version you read. Does not publish a revision.",
        input_schema:
          Schema.object(
            Map.merge(@edit, %{
              "version" => Schema.integer("Version returned by doc_working_copy", minimum: 0),
              "resolve_pending_ids" =>
                Schema.array(
                  "Pending items you have explicitly handled",
                  Schema.uuid("Pending item ID")
                )
            }),
            ~w(document_id base_revision_id version)
          )
      ),
      Tool.new("doc_working_changes", &__MODULE__.working_changes/2,
        title: "Review current formal document changes",
        description:
          "Returns individual net changes against one published base, with provisional UUIDs and conflicts. Does not publish or select anything.",
        input_schema: Schema.object(@document, ["document_id"]),
        annotations: Tool.read_only()
      ),
      Tool.new("doc_pin_proposal", &__MODULE__.pin_proposal/2,
        title: "Pin an individual change for citation",
        description:
          "Persists the single diff under the same UUID and returns its durable rinto:// link. If expired, refresh the review.",
        input_schema: Schema.object(@proposal, ~w(document_id proposal_id))
      ),
      Tool.new("doc_revisions", &__MODULE__.revisions/2,
        title: "List published revisions",
        description:
          "Lists revisions with their parent IDs for comparison. Working copies are not revisions.",
        input_schema: Schema.object(@document, ["document_id"]),
        annotations: Tool.read_only()
      ),
      Tool.new("doc_revision", &__MODULE__.revision/2,
        title: "Read a published revision",
        description:
          "Read this revision and its stable blocks, or read its parent for comparison.",
        input_schema:
          Schema.object(
            Map.put(@document, "revision_id", Schema.uuid("Published revision ID")),
            ~w(document_id revision_id)
          ),
        annotations: Tool.read_only()
      )
    ]
  end

  def publish_draft(%{"document_id" => id} = attrs, ctx) do
    actor = Caller.actor(ctx)
    ops = BlockOps.credit(Map.get(attrs, "block_ops", []), actor.id)

    Reply.run(fn ->
      with {:ok, revision} <-
             documents().create_revision(document(id), Map.put(attrs, "block_ops", ops)) do
        {:ok, DocumentRevisionJSON.data(revision)}
      end
    end)
  end

  def working_copy(%{"document_id" => id}, ctx),
    do: Reply.run(fn -> WorkingCopies.read(document(id), Caller.actor(ctx)) end)

  def save_working_copy(%{"document_id" => id} = attrs, ctx),
    do: Reply.run(fn -> WorkingCopies.save(document(id), Caller.actor(ctx), attrs) end)

  def working_changes(%{"document_id" => id}, _ctx),
    do: Reply.run(fn -> WorkingCopies.review(document(id)) end)

  def pin_proposal(%{"document_id" => id, "proposal_id" => proposal_id}, _ctx),
    do: Reply.run(fn -> WorkingCopies.pin(document(id), proposal_id) end)

  def revisions(%{"document_id" => id}, _ctx) do
    Reply.run(fn ->
      %{
        revisions:
          Enum.map(documents().list_revisions(document(id)), &DocumentRevisionJSON.summary/1)
      }
    end)
  end

  def revision(%{"document_id" => id, "revision_id" => revision_id}, _ctx) do
    Reply.run(fn ->
      document(id) |> documents().get_revision!(revision_id) |> DocumentRevisionJSON.data()
    end)
  end

  defp document(id), do: documents().get_document!(id)
  defp documents, do: Utils.module(:documents)
end
