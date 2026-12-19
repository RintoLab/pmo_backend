defmodule RintoPMOWeb.MCP.RevisionTools do
  @moduledoc false

  alias RintoPMO.Knowledge.{Facts, Habits, Input}
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, CaseContextBudget, Reply, Schema, Tool}

  defp tools(type) do
    [
      {:list, "List current confirmed #{type}s; optional direct labels and semantic search.",
       true},
      {:show,
       "Read the current effective revision or every revision, with direct labels at the top level. " <>
         "When tool:case-context is also granted, attaches top-level case_context (up to 5 summaries) within budget; " <>
         "an absent case_context means not provided (not no cases) and authorized callers may call case-context directly.",
       true},
      {:list_candidates, "List reviewable candidates or explicitly rejected revisions.", true},
      {:register, "Register a #{type} with its first pending revision, not a confirmed #{type}.",
       false},
      {:propose_correction,
       "Submit a correction against the current confirmed revision, or resubmit a rejected initial registration with a null base.",
       false},
      {:confirm, "Confirm the exact pending revision against its expected current revision.",
       false},
      {:reject,
       "Reject the exact pending revision without changing the current confirmed revision.",
       false},
      {:bind_label, "Bind one existing catalogue label without creating labels.", false},
      {:unbind_label, "Remove only the specified #{type}-label binding.", false}
    ]
  end

  @argument_keys Map.new(
                   ~w(id view label_ids label_match label_id q limit include_revisions status
                      base_revision_id revision_id expected_current_revision_id request_id
                      subject applies_to statement evidence)a,
                   &{Atom.to_string(&1), &1}
                 )

  def register(server) do
    tools =
      for {type, context} <- [fact: Facts, habit: Habits],
          {operation, description, read_only?} <- tools(type) do
        Tool.new(
          "#{type}-#{operation}",
          fn args, ctx ->
            call(context, operation, args, ctx, read_only?)
          end,
          description: description,
          input_schema: schema(operation, type),
          annotations: if(read_only?, do: Tool.read_only(), else: %{readOnlyHint: false})
        )
      end

    Tool.register(server, tools)
  end

  defp schema(:list, _type) do
    Schema.object(%{
      "view" => view(),
      "q" =>
        Schema.string("Semantic query. With q, labels filter before vector recall and reranking."),
      "limit" =>
        Schema.integer("Maximum results. Defaults to 10 with q; otherwise no limit.",
          minimum: 1,
          maximum: 50
        ),
      "label_ids" =>
        Schema.array("Direct label IDs; duplicates count once.", Schema.uuid("Label UUID."),
          min_items: 1
        ),
      "label_match" =>
        Schema.enum(
          "Requires label_ids. Defaults to all; any matches at least one label.",
          ~w(all any)
        )
    })
  end

  defp schema(:show, type) do
    Schema.object(
      %{
        "id" => record_id(type),
        "view" =>
          Schema.enum(
            "Both views include direct labels. Only full includes evidence and audit.",
            ~w(essential full)
          ),
        "include_revisions" =>
          Schema.boolean(
            "True returns all revisions with their states, even if none is effective. Omitted or false returns only the current effective revision, or not_found."
          )
      },
      ["id"]
    )
  end

  defp schema(:list_candidates, type) do
    Schema.object(%{
      "status" =>
        Schema.enum(
          "Defaults to pending (only the current review target per #{type}).",
          ~w(pending rejected)
        )
    })
  end

  defp schema(:propose_correction, type) do
    %{"properties" => properties, "required" => required} = schema(:register, type)

    properties
    |> Map.merge(%{
      "id" => record_id(type),
      "base_revision_id" => Schema.nullable(Schema.uuid(correction_base_description(type)))
    })
    |> Schema.object(~w(id base_revision_id request_id))
    |> Map.merge(%{
      "if" => %{"properties" => %{"base_revision_id" => %{"type" => "null"}}},
      "then" => %{"required" => List.delete(required, "request_id")}
    })
  end

  defp schema(:register, :fact), do: KnowledgeAPI.schema(:fact_register)

  defp schema(:register, :habit) do
    update_in(schema(:register, :fact), ["required"], &List.delete(&1, "subject"))
  end

  defp schema(:confirm, _type), do: KnowledgeAPI.schema(:fact_confirm)
  defp schema(:reject, _type), do: KnowledgeAPI.schema(:fact_reject)

  defp schema(operation, _type) when operation in [:bind_label, :unbind_label],
    do: KnowledgeAPI.schema(:fact_label_unbind)

  defp record_id(type), do: Schema.uuid("#{String.capitalize(to_string(type))} UUID.")

  defp correction_base_description(type) do
    content = if type == :fact, do: "subject and statement are", else: "statement is"

    "Current confirmed revision UUID. Explicit null is only for retrying a rejected initial registration; then #{content} required and no fields are inherited. With a UUID, omitted fields inherit the base and null clears applies_to or evidence."
  end

  defp view,
    do:
      Schema.enum(
        "Defaults to essential. Only full includes evidence, labels and audit.",
        ~w(essential full)
      )

  defp call(context, operation, args, ctx, read_only?) do
    input = Map.new(args, fn {key, value} -> {Map.get(@argument_keys, key, key), value} end)
    audit = %{actor_id: Caller.actor(ctx).id, channel: "mcp"}

    Reply.run(fn ->
      result = execute(context, operation, input, audit)

      if read_only? do
        finalize_read(context, operation, input, result, ctx)
      else
        conflict_details(result)
      end
    end)
  end

  defp finalize_read(context, operation, input, result, ctx) do
    checked =
      KnowledgeAPI.within_budget(result, :knowledge_result_too_large,
        protocol_version: ctx.negotiated_protocol_version
      )

    case {operation, checked} do
      {:show, {:ok, detail}} ->
        type = if context == Facts, do: :fact, else: :habit
        record_id = detail[:fact_id] || detail[:habit_id]
        include_revisions? = Map.get(input, :include_revisions, false)

        {:ok, CaseContextBudget.attach_to_tool(type, record_id, include_revisions?, detail, ctx)}

      _ ->
        checked
    end
  end

  defp execute(context, :show, input, _audit), do: context.mcp_show(input)

  defp execute(context, operation, input, _audit)
       when operation in [:list, :list_candidates],
       do: apply(context, operation, [input])

  defp execute(context, operation, input, audit) when operation in [:register, :confirm, :reject],
    do: apply(context, operation, [input, audit])

  defp execute(context, :propose_correction, input, audit), do: context.propose(input, audit)

  defp execute(context, operation, input, audit) when operation in [:bind_label, :unbind_label] do
    with {:ok, %{id: id, label_id: label_id}} <- Input.parse(input, id: :id, label_id: :id) do
      case operation do
        :bind_label -> context.bind_label(id, {:id, label_id}, audit)
        :unbind_label -> context.unbind_label(id, label_id, audit)
      end
    end
    |> Reply.label_write()
  end

  defp conflict_details({:error, {code, details}})
       when code in [:fact_revision_conflict, :habit_revision_conflict] do
    # Reply omits absent details, but an empty live pointer is meaningful here.
    details = %{
      details
      | current_revision_id: details.current_revision_id || "null",
        pending_revision_id: details.pending_revision_id || "null"
    }

    {:error, code, details}
  end

  defp conflict_details(result), do: result
end
