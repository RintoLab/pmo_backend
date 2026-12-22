defmodule RintoPMOWeb.MCP.RevisionTools do
  @moduledoc false

  alias RintoPMO.Knowledge.{Approval, Facts, Habits, Input, Manuscripts}
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, KnowledgeRead, Reply, Schema, Tool}

  defp tools(type) do
    [
      {:list, "List current confirmed #{type}s; optional direct labels and semantic search.",
       true},
      {:show, "Read the effective revision or explicitly select history or exact revision pages.",
       true},
      {:register, "Register a complete #{type} manuscript as its first pending revision.", false},
      {:propose_correction,
       "Submit a complete manuscript with explicit current and pending revision preconditions. Never inherits omitted text.",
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
                   ~w(id view label_ids label_match label_id q limit revision_id expected_current_revision_id)a,
                   &{Atom.to_string(&1), &1}
                 )

  def register(server) do
    tools =
      for {type, context} <- [fact: Facts, habit: Habits],
          {operation, description, read_only?} <- tools(type) do
        Tool.new(
          "#{type}-#{operation}",
          fn args, ctx ->
            call(type, context, operation, args, ctx, read_only?)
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

  defp schema(:show, type), do: KnowledgeRead.schema(type)

  defp schema(:propose_correction, type) do
    manuscript_fields()
    |> Map.merge(%{
      "id" => Schema.uuid("#{type} record ID"),
      "base_revision_id" =>
        Schema.nullable(
          Schema.uuid("Expected confirmed revision, or explicit null after initial rejection.")
        ),
      "expected_pending_revision_id" =>
        Schema.nullable(Schema.uuid("Expected live pending revision, or explicit null if none."))
    })
    |> Schema.object(
      ~w(id base_revision_id expected_pending_revision_id title markdown request_id)
    )
  end

  defp schema(:register, _type),
    do: Schema.object(manuscript_fields(), ~w(title markdown request_id))

  defp schema(:confirm, _type), do: KnowledgeAPI.schema(:fact_confirm)
  defp schema(:reject, _type), do: KnowledgeAPI.schema(:fact_reject)

  defp schema(operation, _type) when operation in [:bind_label, :unbind_label],
    do: KnowledgeAPI.schema(:fact_label_unbind)

  defp manuscript_fields do
    %{
      "title" =>
        Map.put(
          Schema.string("Whole title; send the empty string for no title."),
          "maxLength",
          512
        ),
      "markdown" =>
        Map.merge(Schema.string("Complete nonblank Markdown body."), %{
          "minLength" => 1,
          "maxLength" => 65_536
        }),
      "request_id" =>
        Map.merge(Schema.string("Stable request ID. Reuse only for this exact input."), %{
          "minLength" => 1,
          "maxLength" => 128
        })
    }
  end

  defp view,
    do:
      Schema.enum(
        "Defaults to essential. Only full includes evidence, labels and audit.",
        ~w(essential full)
      )

  defp call(type, _context, :show, args, ctx, true),
    do: Reply.run(fn -> KnowledgeRead.tool(type, args, ctx) end)

  defp call(type, _context, :register, args, ctx, false),
    do: Reply.run(fn -> Manuscripts.register(Caller.requirement_caller(ctx), type, args) end)

  defp call(type, _context, :propose_correction, args, ctx, false) do
    {id, manuscript} = Map.pop!(args, "id")
    Reply.run(fn -> Manuscripts.propose(Caller.requirement_caller(ctx), type, id, manuscript) end)
  end

  defp call(type, context, operation, args, ctx, read_only?) do
    input = Map.new(args, fn {key, value} -> {Map.get(@argument_keys, key, key), value} end)
    audit = %{actor_id: ctx.auth.actor_id, channel: "mcp"}

    Reply.run(fn ->
      result =
        if operation in [:confirm, :reject] do
          Approval.submit(Caller.requirement_caller(ctx), type, operation, input, audit)
        else
          execute(context, operation, input, audit)
        end

      if read_only? do
        KnowledgeAPI.within_budget(result, :knowledge_result_too_large,
          protocol_version: ctx.negotiated_protocol_version
        )
      else
        result
      end
    end)
  end

  defp execute(context, :list, input, _audit), do: context.list(input)

  defp execute(context, operation, input, audit) when operation in [:bind_label, :unbind_label] do
    with {:ok, %{id: id, label_id: label_id}} <- Input.parse(input, id: :id, label_id: :id) do
      case operation do
        :bind_label -> context.bind_label(id, {:id, label_id}, audit)
        :unbind_label -> context.unbind_label(id, label_id, audit)
      end
    end
    |> Reply.label_write()
  end
end
