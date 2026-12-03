defmodule RintoPMOWeb.MCP.KnowledgeTools do
  @moduledoc false

  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, Reply, Tool}

  @tools [
    habit_register: {"Register an unconfirmed habit and its optional reference", false},
    habit_list:
      {"List habits by independent confirmation and archive states and optional label_id", true},
    habit_show: {"Read a habit, its reference and the skills that cite it", true},
    label_list:
      {"List all labels, including labels not currently bound to any habit or skill", true},
    habit_label_list: {"List labels bound directly to a habit (id)", true},
    habit_label_bind:
      {"Bind an existing label_id or find/create a label by name and value, without duplicate bindings",
       false},
    habit_label_unbind: {"Remove only the specified binding, not the label", false},
    label_cleanup:
      {"Preview unbound labels by default; execute=true rechecks and deletes only labels with no habit (including archived) or skill binding",
       false},
    habit_skill_read:
      {"Read all confirmed, unarchived habit bodies as one temporary skill", true},
    habit_archive: {"Archive habits, optionally verifying their link to a recorded skill", false},
    skill_record: {"Record a published skill and its source habits", false},
    skill_list: {"List published skill records, optionally by directly bound label_id", true},
    skill_show: {"Read a published skill record and its source habits", true},
    skill_label_list: {"List labels bound directly to a published skill (id)", true},
    skill_label_bind:
      {"Bind an existing label_id or find/create a label by name and value, without duplicate bindings",
       false},
    skill_label_unbind: {"Remove only the specified binding, not the label", false},
    fact_register: {"Register a project fact for confirmation in the PMO interface", false},
    fact_list: {"List project facts, including the pending confirmation queue", true},
    fact_show:
      {"Read a project fact, its current revision, pending candidates and history", true},
    fact_search: {"Find current facts by meaning within one PMO project", true},
    fact_propose_correction:
      {"Propose a correction with evidence for confirmation in the PMO interface", false}
  ]

  def register(server, toolset) do
    tools =
      Enum.map(@tools, fn {name, {description, read_only}} ->
        Tool.new(Atom.to_string(name), fn args, ctx -> call(name, args, ctx) end,
          description: description,
          input_schema: KnowledgeAPI.schema(name),
          annotations: if(read_only, do: Tool.read_only(), else: %{readOnlyHint: false})
        )
      end)

    Tool.register(server, tools, toolset)
  end

  defp call(operation, args, ctx) do
    audit = %{
      actor_id: Caller.actor(ctx).id,
      channel: "mcp"
    }

    Reply.run(fn -> KnowledgeAPI.call(operation, args, audit, :mcp) end)
  end
end
