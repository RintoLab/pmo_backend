defmodule RintoPMOWeb.MCP.FactTools do
  @moduledoc false

  alias RintoPMO.Knowledge.{Facts, Input}
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  @tools [
    {"fact-list", :list,
     "List current confirmed facts; optional direct labels and semantic search.", true},
    {"fact-show", :show,
     "Read the current effective revision, or explicitly request every revision.", true},
    {"fact-list_candidates", :list_candidates,
     "List reviewable candidates or explicitly rejected revisions.", true},
    {"fact-register", :register,
     "Register a fact with its first pending revision, not a confirmed fact.", false},
    {"fact-propose_correction", :propose,
     "Submit a correction against the current confirmed revision, or resubmit a rejected initial registration with a null base.",
     false},
    {"fact-confirm", :confirm,
     "Confirm the exact pending revision against its expected current revision.", false},
    {"fact-reject", :reject,
     "Reject the exact pending revision without changing the current confirmed revision.", false},
    {"fact-bind_label", :bind_label, "Bind one existing catalogue label without creating labels.",
     false},
    {"fact-unbind_label", :unbind_label, "Remove only the specified fact-label binding.", false}
  ]

  @argument_keys Map.new(
                   ~w(id view label_ids label_match label_id q limit include_revisions status
                      base_revision_id revision_id expected_current_revision_id request_id
                      subject applies_to statement evidence)a,
                   &{Atom.to_string(&1), &1}
                 )

  def register(server) do
    tools =
      Enum.map(@tools, fn {name, operation, description, read_only?} ->
        Tool.new(name, fn args, ctx -> call(operation, args, ctx, read_only?) end,
          description: description,
          input_schema: schema(operation),
          annotations: if(read_only?, do: Tool.read_only(), else: %{readOnlyHint: false})
        )
      end)

    Tool.register(server, tools)
  end

  defp schema(:list) do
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

  defp schema(:show) do
    Schema.object(
      %{
        "id" => Schema.uuid("Fact UUID."),
        "view" => view(),
        "include_revisions" =>
          Schema.boolean(
            "True returns all revisions with their states, even if none is effective. Omitted or false returns only the current effective revision, or not_found."
          )
      },
      ["id"]
    )
  end

  defp schema(:list_candidates) do
    Schema.object(%{
      "status" =>
        Schema.enum(
          "Defaults to pending (only the current review target per fact).",
          ~w(pending rejected)
        )
    })
  end

  defp schema(:propose) do
    properties = KnowledgeAPI.schema(:fact_register)["properties"]

    properties
    |> Map.merge(%{
      "id" => Schema.uuid("Fact UUID."),
      "base_revision_id" =>
        Schema.nullable(
          Schema.uuid(
            "Current confirmed revision UUID. Explicit null is only for retrying a rejected initial registration; then subject and statement are required and no fields are inherited. With a UUID, omitted fields inherit the base and null clears applies_to or evidence."
          )
        )
    })
    |> Schema.object(~w(id base_revision_id request_id))
    |> Map.merge(%{
      "if" => %{"properties" => %{"base_revision_id" => %{"type" => "null"}}},
      "then" => %{"required" => ~w(subject statement)}
    })
  end

  defp schema(:register), do: KnowledgeAPI.schema(:fact_register)
  defp schema(:confirm), do: KnowledgeAPI.schema(:fact_confirm)
  defp schema(:reject), do: KnowledgeAPI.schema(:fact_reject)

  defp schema(operation) when operation in [:bind_label, :unbind_label],
    do: KnowledgeAPI.schema(:fact_label_unbind)

  defp view,
    do:
      Schema.enum(
        "Defaults to essential. Only full includes evidence, labels and audit.",
        ~w(essential full)
      )

  defp call(operation, args, ctx, read_only?) do
    input = Map.new(args, fn {key, value} -> {Map.get(@argument_keys, key, key), value} end)
    audit = %{actor_id: Caller.actor(ctx).id, channel: "mcp"}

    Reply.run(fn ->
      result = execute(operation, input, audit)

      if read_only? do
        KnowledgeAPI.within_budget(result, :knowledge_result_too_large,
          protocol_version: ctx.negotiated_protocol_version
        )
      else
        conflict_details(result)
      end
    end)
  end

  defp execute(:list, input, _audit), do: Facts.list(input)
  defp execute(:show, input, _audit), do: Facts.show(input)
  defp execute(:list_candidates, input, _audit), do: Facts.list_candidates(input)
  defp execute(:register, input, audit), do: Facts.register(input, audit)
  defp execute(:propose, input, audit), do: Facts.propose(input, audit)
  defp execute(:confirm, input, audit), do: Facts.confirm(input, audit)
  defp execute(:reject, input, audit), do: Facts.reject(input, audit)

  defp execute(operation, input, audit) when operation in [:bind_label, :unbind_label] do
    with {:ok, %{id: id, label_id: label_id}} <- Input.parse(input, id: :id, label_id: :id) do
      case operation do
        :bind_label -> Facts.bind_label(id, {:id, label_id}, audit)
        :unbind_label -> Facts.unbind_label(id, label_id, audit)
      end
    end
  end

  defp conflict_details({:error, {:fact_revision_conflict, details}}) do
    # Reply omits absent details, but an empty live pointer is meaningful here.
    details = %{
      details
      | current_revision_id: details.current_revision_id || "null",
        pending_revision_id: details.pending_revision_id || "null"
    }

    {:error, :fact_revision_conflict, details}
  end

  defp conflict_details(result), do: result
end
