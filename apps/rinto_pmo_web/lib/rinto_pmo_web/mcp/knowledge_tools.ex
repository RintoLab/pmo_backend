defmodule RintoPMOWeb.MCP.KnowledgeTools do
  @moduledoc false

  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, Reply, Tool}

  @tools [
    habit_register: {"Register an unconfirmed habit and its optional reference", false},
    habit_list:
      {"List habit records, or use view=effective for complete confirmed, unarchived bodies; optional label and semantic q",
       true},
    habit_show: {"Read a habit, its reference and the skills that cite it", true},
    label_list:
      {"List the shared catalogue; optionally filter by exact key (k) or key/value (k and v)",
       true},
    habit_label_list: {"List labels bound directly to a habit (id)", true},
    habit_label_bind: {"Bind a catalogue label by ID without creating new labels", false},
    habit_label_unbind: {"Remove only the specified binding, not the label", false},
    label_create: {"Governance: explicitly register a shared name/value pair", false},
    label_cleanup:
      {"Preview unused labels (optionally one id); execute=true deletes only still-unused labels",
       false},
    habit_skill_read:
      {"Deprecated: use habit_list with view=effective. Assemble confirmed, unarchived habit bodies",
       true},
    habit_search: {"Find confirmed, unarchived habits by meaning", true},
    habit_update: {"Edit the specified habit generation and return it to review", false},
    habit_confirm: {"Confirm the habit generation you reviewed", false},
    habit_archive: {"Archive habits, optionally verifying approved full skill coverage", false},
    skill_submit: {"Submit exact skill content with its confirmed source generations", false},
    skill_update:
      {"Change exact skill content or declared sources and require review again", false},
    skill_confirm: {"Confirm the skill artifact generation you reviewed", false},
    skill_review_source:
      {"Record that an unchanged skill covers the confirmed habit generation", false},
    skill_list: {"List approved skills; explicitly include pending records for review", true},
    skill_show: {"Read an approved artifact or explicitly inspect a candidate for review", true},
    skill_label_list: {"List labels bound directly to a skill", true},
    skill_label_bind: {"Bind a catalogue label by ID without creating new labels", false},
    skill_label_unbind: {"Remove only the specified binding, not the label", false},
    fact_register: {"Register a fact candidate without project ownership", false},
    fact_list:
      {"List fact records, or use view=effective for complete current statements; optional label and semantic q",
       true},
    fact_show: {"Read a fact with its current revision, pending candidates and history", true},
    fact_search: {"Find current unarchived facts by meaning and optional direct label", true},
    fact_skill_read:
      {"Deprecated: use fact_list with view=effective. Assemble current unarchived statements",
       true},
    fact_propose_correction:
      {"Propose a correction with evidence against the current revision", false},
    fact_confirm:
      {"Confirm the exact fact candidate against its expected current revision", false},
    fact_archive: {"Archive facts while retaining their revisions and labels", false},
    fact_retry_embedding: {"Retry indexing the current fact revision", false},
    fact_label_list: {"List labels bound directly to a fact", true},
    fact_label_bind: {"Bind a catalogue label by ID without creating new labels", false},
    fact_label_unbind: {"Remove only the specified binding, not the label", false}
  ]

  def register(server) do
    tools =
      for {operation, {description, read_only}} <- @tools, name <- protocol_names(operation) do
        Tool.new(name, fn args, ctx -> call(operation, args, ctx) end,
          description: description,
          input_schema: KnowledgeAPI.schema(operation),
          annotations: if(read_only, do: Tool.read_only(), else: %{readOnlyHint: false})
        )
      end

    Tool.register(server, tools)
  end

  # Historical definitions remain private; only the hyphenated identities are published.
  defp protocol_names(operation) when operation in [:label_list, :label_create, :label_cleanup] do
    name = Atom.to_string(operation)
    [name, String.replace(name, "_", "-")]
  end

  defp protocol_names(operation), do: [Atom.to_string(operation)]

  defp call(operation, args, ctx) do
    audit = %{
      actor_id: Caller.actor(ctx).id,
      channel: "mcp"
    }

    Reply.run(fn -> KnowledgeAPI.call(operation, args, audit, :mcp) end)
  end
end
