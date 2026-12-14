defmodule RintoPMOWeb.MCP.KnowledgeTools do
  @moduledoc false

  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, Reply, Tool}

  @tools [
    label_list:
      {"Return {property name: {option value: label UUID}} for all options, including unbound ones, or {} if none match. " <>
         "Optionally filter by k or k and v. Exact after trimming and PostgreSQL lower (k: 1..128, v: 1..256 UTF-8 bytes).",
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

  defp call(:label_list, args, ctx) do
    audit = %{
      actor_id: Caller.actor(ctx).id,
      channel: "mcp"
    }

    Reply.run(fn ->
      with {:ok, labels} <- KnowledgeAPI.call(:label_list, args, audit, :mcp) do
        {:ok, label_index(labels)}
      end
    end)
  end

  defp label_index(labels) do
    Enum.reduce(labels, %{}, fn %{name: name, value: value, id: id}, index ->
      Map.update(index, name, %{value => id}, &Map.put(&1, value, id))
    end)
  end
end
