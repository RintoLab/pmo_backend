defmodule RintoPMOWeb.MCP.ReviewTools do
  @moduledoc "Compatibility names for clients using the former review collection tools."

  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.MCP.WorksetTools

  def register(server, toolset), do: Tool.register(server, tools(), toolset)

  def aliases do
    Map.new(WorksetTools.tools(), fn tool -> {alias_name(tool.name), tool.name} end)
  end

  defp alias_name(name), do: String.replace_prefix(name, "workset_", "review_")

  def tools do
    Enum.map(WorksetTools.tools(), fn tool ->
      name = alias_name(tool.name)

      opts =
        tool.opts
        |> Keyword.put(
          :description,
          "Legacy alias for #{tool.name}. Prefer #{tool.name} for new work."
        )
        |> Keyword.update!(:input_schema, &legacy_schema/1)

      handler = fn args, ctx ->
        args |> workset_args() |> tool.handler.(ctx) |> legacy_result()
      end

      Tool.new(name, handler, opts)
    end)
  end

  defp legacy_schema(schema) do
    properties = rename_key(schema["properties"], "workset_id", "review_id")
    required = Enum.map(schema["required"], &if(&1 == "workset_id", do: "review_id", else: &1))
    %{schema | "properties" => properties, "required" => required}
  end

  defp workset_args(args) do
    # Only the protocol's parent id is renamed; arbitrary meta and content are untouched.
    args |> Map.delete("workset_id") |> rename_key("review_id", "workset_id")
  end

  defp legacy_result(%{"worksets" => worksets}), do: %{"reviews" => worksets}

  defp legacy_result(%{"documents" => documents} = result),
    do: Map.put(result, "documents", Enum.map(documents, &legacy_document/1))

  defp legacy_result(%{"workset_id" => _id} = result), do: legacy_document(result)
  defp legacy_result(result), do: result

  defp legacy_document(document), do: rename_key(document, "workset_id", "review_id")

  defp rename_key(map, from, to) do
    case Map.pop(map, from) do
      {nil, _rest} -> map
      {value, rest} -> Map.put(rest, to, value)
    end
  end
end
