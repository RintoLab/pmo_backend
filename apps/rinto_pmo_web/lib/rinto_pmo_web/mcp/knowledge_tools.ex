defmodule RintoPMOWeb.MCP.KnowledgeTools do
  @moduledoc false

  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, Reply, Tool}

  @tools [
    label_list:
      {"List labels by k or k and v. Exact after trimming and PostgreSQL lower (k: 1..128, v: 1..256 UTF-8 bytes).",
       true}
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
