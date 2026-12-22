defmodule RintoPMOWeb.MCP.KnowledgeDiscussionTools do
  @moduledoc false

  alias RintoPMO.Knowledge.Discussion
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  def register(server) do
    Tool.register(server, Enum.flat_map([:fact, :habit], &tools/1))
  end

  defp tools(type) do
    exact = %{
      "id" => Schema.uuid("Knowledge record ID"),
      "revision_id" => Schema.uuid("Exact business revision ID")
    }

    root = %{"annotation_id" => Schema.uuid("Root discussion ID on this version")}
    prose = %{"content" => Schema.string("Markdown discussion content")}

    anchor = %{
      "block_id" => Schema.uuid("Logical block ID"),
      "selection" =>
        Schema.object(
          %{
            "start" => Schema.integer("Inclusive UTF-8 byte offset", minimum: 0),
            "end" => Schema.integer("Exclusive UTF-8 byte offset", minimum: 1),
            "quote" => Schema.string("Exact text at these offsets")
          },
          ~w(start end quote)
        )
    }

    [
      Tool.new("#{type}-list_annotations", &list(type, &1, &2),
        description:
          "Read discussions on the exact knowledge version; also requires the same kind's show or template grant.",
        input_schema: Schema.object(Map.merge(exact, root), ~w(id revision_id)),
        annotations: Tool.read_only()
      ),
      Tool.new("#{type}-create_annotation", &create(type, &1, &2),
        description:
          "Discuss this exact version, a logical block, or a byte-range selection. Requires exact version visibility.",
        input_schema:
          Schema.object(Map.merge(exact, Map.merge(prose, anchor)), ~w(id revision_id content)),
        annotations: %{readOnlyHint: false}
      ),
      Tool.new("#{type}-reply_annotation", &reply(type, &1, &2),
        description:
          "Reply to an open discussion on the same exact version. Requires exact version visibility.",
        input_schema:
          Schema.object(
            exact |> Map.merge(root) |> Map.merge(prose),
            ~w(id revision_id annotation_id content)
          ),
        annotations: %{readOnlyHint: false}
      )
    ]
  end

  defp list(type, args, ctx) do
    Reply.run(fn ->
      result =
        case Discussion.list(
               Caller.requirement_caller(ctx),
               target(type, args),
               args["annotation_id"]
             ) do
          {:ok, notes} when is_list(notes) -> {:ok, %{annotations: notes}}
          other -> other
        end

      KnowledgeAPI.within_budget(result, :knowledge_result_too_large,
        protocol_version: ctx.negotiated_protocol_version
      )
    end)
  end

  defp create(type, args, ctx) do
    Reply.run(fn ->
      Discussion.create(
        Caller.requirement_caller(ctx),
        target(type, args),
        Map.drop(args, ~w(id revision_id))
      )
    end)
  end

  defp reply(type, args, ctx) do
    Reply.run(fn ->
      Discussion.reply(
        Caller.requirement_caller(ctx),
        target(type, args),
        args["annotation_id"],
        Map.take(args, ["content"])
      )
    end)
  end

  defp target(type, args), do: {type, args["id"], args["revision_id"]}
end
