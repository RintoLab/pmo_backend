defmodule RintoPMOWeb.MCP.KnowledgeTools do
  @moduledoc false

  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, Reply, Tool}

  @tools [
    label_list:
      {"List the shared catalogue; optionally filter by exact key (k) or key/value (k and v)",
       true},
    label_create: {"Governance: explicitly register a shared name/value pair", false},
    label_cleanup:
      {"Preview unused labels (optionally one id); execute=true deletes only still-unused labels",
       false}
  ]

  def register(server) do
    tools =
      for {operation, {description, read_only}} <- @tools do
        name = operation |> Atom.to_string() |> String.replace("_", "-")

        Tool.new(name, fn args, ctx -> call(operation, args, ctx) end,
          description: description,
          input_schema: KnowledgeAPI.schema(operation),
          annotations: if(read_only, do: Tool.read_only(), else: %{readOnlyHint: false})
        )
      end

    Tool.register(server, tools)
  end

  defp call(operation, args, ctx) do
    audit = %{
      actor_id: Caller.actor(ctx).id,
      channel: "mcp"
    }

    Reply.run(fn -> KnowledgeAPI.call(operation, args, audit, :mcp) end)
  end
end
