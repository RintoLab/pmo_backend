defmodule RintoPMOWeb.MCP.CaseTools do
  @moduledoc false

  alias RintoPMO.Cases.{Access, Content, Reads, Writes}
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, Capabilities, Reply, Schema, Tool}

  @tools [
    {:list, "case-list", "List cases; no related knowledge is expanded."},
    {:search, "case-search", "Search authorized current case Markdown and titles."},
    {:show, "case-show",
     "Read current case and authorized related knowledge. Use scope=content for current editing blocks."},
    {:revisions, "case-list_revisions", "List revision metadata for one case."},
    {:revision, "case-get_revision", "Read one exact case revision."},
    {:register, "case-register", "Register an independent case with title and Markdown."},
    {:update, "case-update",
     "Amend a case using a current revision and ordered block operations."},
    {{:fact, true}, "case-link_fact", "Link a readable Fact to a case."},
    {{:fact, false}, "case-unlink_fact", "Remove a readable Fact relation."},
    {{:habit, true}, "case-link_habit", "Link a readable Habit to a case."},
    {{:habit, false}, "case-unlink_habit", "Remove a readable Habit relation."},
    {{:label, true}, "case-bind_label", "Bind a direct case label."},
    {{:label, false}, "case-unbind_label", "Remove a direct case label."},
    {{:mark, true}, "case-void", "Mark a case pending deletion; does not delete or hide it."},
    {{:mark, false}, "case-unvoid", "Clear a case's pending deletion flag."}
  ]

  def register(server) do
    definitions =
      Enum.map(@tools, fn {op, name, description} ->
        read = op in [:list, :search, :show, :revisions, :revision]

        Tool.new(name, fn args, context -> call(op, args, context) end,
          description: description,
          input_schema: schema(op),
          annotations: if(read, do: Tool.read_only(), else: %{readOnlyHint: false})
        )
      end)

    Tool.register(server, definitions)
  end

  def access(context),
    do:
      Access.mcp(
        Caller.actor(context),
        Capabilities.available_keys(context),
        Caller.document_caller(context)
      )

  defp call(op, args, context) do
    Reply.run(fn ->
      result = execute(op, access(context), args)

      if op in [:list, :search, :revisions] do
        KnowledgeAPI.within_budget(result, :knowledge_result_too_large,
          protocol_version: context.negotiated_protocol_version
        )
      else
        result
      end
    end)
  end

  defp execute(op, access, args) when op in [:list, :search], do: Reads.list(access, args, op)

  defp execute(:show, access, %{"id" => id} = args),
    do: Reads.show(access, id, args["scope"], include_content_ref: true)

  defp execute(:revisions, access, %{"id" => id} = args),
    do: Reads.revisions(access, id, Map.delete(args, "id"), include_content_ref: true)

  defp execute(:revision, _access, %{"id" => id, "revision_id" => rid}),
    do: Reads.revision(id, rid, include_content_ref: true)

  defp execute(:register, access, args), do: Content.register(access, args)

  defp execute(:update, access, %{"id" => id} = args),
    do: Content.update(access, id, Map.delete(args, "id"))

  defp execute({:label, desired}, access, %{"id" => id, "label_id" => target}),
    do: Writes.set_label(access, id, target, desired)

  defp execute({:mark, desired}, access, %{"id" => id, "request_id" => request_id}),
    do: Writes.mark(access, id, desired, request_id)

  defp execute({type, desired}, access, %{"id" => id, "target_id" => target}),
    do: Writes.set_knowledge(access, id, type, target, desired)

  defp schema(op) when op in [:list, :search] do
    filters =
      Map.merge(paging(), %{
        "pending_delete" =>
          Schema.boolean("Filter pending deletion; omission returns both states.", nil),
        "view" =>
          Schema.enum(
            "Full adds the case body and direct labels, not related knowledge.",
            ~w(essential full)
          ),
        "label_ids" =>
          Schema.array("Direct case label UUIDs.", Schema.uuid("Label UUID"),
            min_items: 1,
            max_items: 50
          ),
        "label_match" => Schema.enum("Defaults to all.", ~w(all any))
      })

    if op == :search,
      do: Schema.object(Map.put(filters, "q", Schema.string("Literal search string.")), ["q"]),
      else: Schema.object(filters)
  end

  defp schema(:show),
    do:
      Schema.object(
        Map.put(id(), "scope", Schema.enum("Edit current content blocks only.", ["content"])),
        ["id"]
      )

  defp schema(:revisions), do: Schema.object(Map.merge(id(), paging()), ["id"])
  defp schema(:revision), do: with_id("revision_id", "Case revision UUID")

  defp schema(:register) do
    Schema.object(
      %{
        "title" => Schema.string("Single-line case title."),
        "markdown" => Schema.string("Complete Markdown of the recorded judgment."),
        "request_id" => Schema.uuid("Stable creation request UUID.")
      },
      ~w(title markdown request_id)
    )
  end

  defp schema(:update) do
    Schema.object(
      Map.merge(id(), %{
        "base_revision_id" => Schema.uuid("Current case revision UUID."),
        "title" => Schema.string("Optional replacement title."),
        "block_ops" =>
          Schema.array(
            "Ordered update, delete, move_after and insert_after operations. Insertions use client_ref; after_block_id (nullable) or after_client_ref identifies a predecessor.",
            %{"type" => "object"}
          )
      }),
      ~w(id base_revision_id)
    )
  end

  defp schema({:label, _}), do: with_id("label_id", "Label UUID")
  defp schema({:mark, _}), do: with_id("request_id", "Stable logical request UUID")
  defp schema({_type, _}), do: with_id("target_id", "Knowledge entity UUID")

  defp id, do: %{"id" => Schema.uuid("Case UUID")}

  defp with_id(key, description),
    do: Schema.object(Map.put(id(), key, Schema.uuid(description)), ["id", key])

  defp paging,
    do: %{
      "cursor" => Schema.string("Opaque continuation cursor."),
      "limit" => Schema.integer("Page size.", minimum: 1, maximum: 50)
    }
end
