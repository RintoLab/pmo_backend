defmodule RintoPMOWeb.MCP.RevisionTools do
  @moduledoc false

  alias RintoPMO.Knowledge.{Approval, FactReads, Input, Labels, Manuscripts}
  alias RintoPMO.MCPCredentials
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
      for type <- [:fact, :habit],
          {operation, description, read_only?} <- tools(type) do
        Tool.new(
          "#{type}-#{operation}",
          fn args, ctx ->
            call(type, operation, args, ctx)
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
        "Defaults to essential (bounded summary for dedicated knowledge). Full includes Markdown, labels and audit.",
        ~w(essential full)
      )

  defp call(type, :show, args, ctx),
    do: Reply.run(fn -> KnowledgeRead.tool(type, args, ctx) end)

  defp call(type, :register, args, ctx),
    do: Reply.run(fn -> Manuscripts.register(Caller.requirement_caller(ctx), type, args) end)

  defp call(type, :propose_correction, args, ctx) do
    {id, manuscript} = Map.pop!(args, "id")
    Reply.run(fn -> Manuscripts.propose(Caller.requirement_caller(ctx), type, id, manuscript) end)
  end

  defp call(type, :list, args, ctx) do
    Reply.run(fn -> authorized_list(type, input(args), ctx) end)
  end

  defp call(type, operation, args, ctx) when operation in [:confirm, :reject] do
    audit = %{actor_id: ctx.auth.actor_id, channel: "mcp"}

    Reply.run(fn ->
      Approval.submit(Caller.requirement_caller(ctx), type, operation, input(args), audit)
    end)
  end

  defp call(type, operation, args, ctx) do
    Reply.run(fn ->
      with {:ok, %{id: id, label_id: label_id}} <-
             Input.parse(input(args), id: :id, label_id: :id) do
        Labels.write_knowledge(Caller.requirement_caller(ctx), type, operation, id, label_id)
      end
      |> Reply.label_write()
    end)
  end

  defp authorized_list(type, input, ctx) do
    %{actor_id: actor, credential_id: credential} = ctx.auth
    grant = fn -> MCPCredentials.current_grant(credential, actor, "tool:#{type}-list") end

    with {:ok, generation} <- grant.() do
      authorize = fn -> confirm_grant(grant.(), generation) end

      result =
        type
        |> FactReads.list(input, authorize)
        |> KnowledgeAPI.within_budget(:knowledge_result_too_large,
          protocol_version: ctx.negotiated_protocol_version
        )

      with :ok <- authorize.(), do: result
    end
  end

  defp confirm_grant({:ok, generation}, generation), do: :ok
  defp confirm_grant({:ok, _changed}, _original), do: {:error, :forbidden}
  defp confirm_grant(error, _generation), do: error

  defp input(args),
    do: Map.new(args, fn {key, value} -> {Map.get(@argument_keys, key, key), value} end)
end
