defmodule RintoPMOWeb.MCP.RequirementBodyTools do
  @moduledoc false

  alias RintoPMO.Requirements.{Discussion, History}
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  def tools do
    revision = %{
      "id" => Schema.uuid("Requirement ID"),
      "body_revision_id" => Schema.uuid("Exact requirement body revision ID")
    }

    root = %{"annotation_id" => Schema.uuid("Root discussion ID on this version")}
    prose = %{"content" => Schema.string("Markdown discussion content")}
    exact = ~w(id body_revision_id)

    [
      Tool.new("requirement-list_revisions", &list_revisions/2,
        title: "List requirement body versions",
        description:
          "Lists body version IDs, creators, times and current status without content or access to other documents.",
        input_schema: Schema.object(Map.take(revision, ["id"]), ["id"]),
        annotations: Tool.read_only()
      ),
      Tool.new("requirement-get_revision", &get_revision/2,
        title: "Read an exact requirement body version",
        description:
          "Reads the title and description of the specified version on this requirement, not the current version of an associated document.",
        input_schema: Schema.object(revision, exact),
        annotations: Tool.read_only()
      ),
      Tool.new("requirement-list_annotations", &list_annotations/2,
        title: "Read discussion on a requirement body version",
        description:
          "Requires the requirement template (current body only) or exact body version read access as well.",
        input_schema: Schema.object(Map.merge(revision, root), exact),
        annotations: Tool.read_only()
      ),
      Tool.new("requirement-create_annotation", &create_annotation/2,
        title: "Discuss a requirement body version",
        description:
          "Requires exact body read access, or template read access for the current body. Omit the block and selection to discuss the whole version.",
        input_schema:
          Schema.object(
            Map.merge(
              revision,
              Map.merge(prose, %{
                "block_id" => Schema.uuid("Logical block ID"),
                "selection" => selection()
              })
            ),
            exact ++ ["content"]
          )
      ),
      Tool.new("requirement-reply_annotation", &reply_annotation/2,
        title: "Reply on a requirement body version",
        description:
          "Replies to a root discussion on the same body version. Requires independent version read access.",
        input_schema:
          Schema.object(
            revision |> Map.merge(root) |> Map.merge(prose),
            exact ++ ~w(annotation_id content)
          )
      )
    ]
  end

  defp selection do
    Schema.object(
      %{
        "start" => Schema.integer("Inclusive UTF-8 byte offset", minimum: 0),
        "end" => Schema.integer("Exclusive UTF-8 byte offset", minimum: 1),
        "quote" => Schema.string("Exact text at the selected offsets")
      },
      ~w(start end quote)
    )
  end

  defp list_revisions(%{"id" => id}, ctx),
    do:
      Reply.run(fn ->
        with {:ok, rows} <- History.directory(Caller.requirement_caller(ctx), id),
             do: {:ok, %{revisions: rows}}
      end)

  defp get_revision(%{"id" => id, "body_revision_id" => rid}, ctx),
    do: Reply.run(fn -> History.exact(Caller.requirement_caller(ctx), id, rid) end)

  defp list_annotations(args, ctx) do
    Reply.run(fn ->
      case Discussion.list(Caller.requirement_caller(ctx), target(args), args["annotation_id"]) do
        {:ok, notes} when is_list(notes) -> {:ok, %{annotations: notes}}
        result -> result
      end
    end)
  end

  defp create_annotation(args, ctx),
    do:
      Reply.run(fn ->
        Discussion.create(
          Caller.requirement_caller(ctx),
          target(args),
          Map.drop(args, ~w(id body_revision_id))
        )
      end)

  defp reply_annotation(args, ctx),
    do:
      Reply.run(fn ->
        Discussion.reply(
          Caller.requirement_caller(ctx),
          target(args),
          args["annotation_id"],
          Map.take(args, ["content"])
        )
      end)

  defp target(args), do: {args["id"], args["body_revision_id"]}
end
