defmodule RintoPMOWeb.MCP.KnowledgeDiscussionTools do
  @moduledoc false

  alias RintoPMO.Documents.RevisionDiscussion
  alias RintoPMO.Knowledge.{Content, RevisionReads}
  alias RintoPMO.Reviews.Authority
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
    caller = Caller.requirement_caller(ctx)
    rid = args["revision_id"]

    Reply.run(fn ->
      result =
        with {:ok, {doc_id, phys_rev_id}} <- resolve_revision(caller, type, args["id"], rid) do
          fetch_knowledge_annotations(caller, doc_id, phys_rev_id, args["annotation_id"], rid)
        end

      KnowledgeAPI.within_budget(result, :knowledge_result_too_large,
        protocol_version: ctx.negotiated_protocol_version
      )
    end)
  end

  defp fetch_knowledge_annotations(caller, doc_id, phys_rev_id, nil, rid) do
    with {:ok, notes} <- RevisionDiscussion.list_annotations(caller, doc_id, phys_rev_id) do
      {:ok, %{annotations: Enum.map(notes, &project_note(&1, rid))}}
    end
  end

  defp fetch_knowledge_annotations(caller, doc_id, phys_rev_id, aid, rid) do
    with {:ok, note} <- RevisionDiscussion.get_annotation(caller, doc_id, phys_rev_id, aid) do
      {:ok, project_note(note, rid)}
    end
  end

  defp create(type, args, ctx) do
    caller = Caller.requirement_caller(ctx)
    rid = args["revision_id"]

    Reply.run(fn ->
      with {:ok, {doc_id, phys_rev_id}} <- resolve_revision(caller, type, args["id"], rid),
           {:ok, result} <-
             RevisionDiscussion.create_annotation(
               caller,
               doc_id,
               phys_rev_id,
               Map.drop(args, ~w(id revision_id)),
               error_mode: :mcp
             ) do
        {:ok, format_created_note(result, rid)}
      end
    end)
  end

  defp format_created_note(:committed, _rid), do: %{result: "committed"}
  defp format_created_note(note, rid), do: project_note(note, rid)

  defp reply(type, args, ctx) do
    caller = Caller.requirement_caller(ctx)
    rid = args["revision_id"]

    Reply.run(fn ->
      with {:ok, {doc_id, phys_rev_id}} <- resolve_revision(caller, type, args["id"], rid),
           {:ok, result} <-
             RevisionDiscussion.create_reply(
               caller,
               doc_id,
               phys_rev_id,
               args["annotation_id"],
               Map.take(args, ["content"]),
               error_mode: :mcp
             ) do
        {:ok, format_created_reply(result, rid)}
      end
    end)
  end

  defp format_created_reply(:committed, _rid), do: %{result: "committed"}
  defp format_created_reply(reply, rid), do: project_reply(reply, rid)

  defp resolve_revision(caller, type, id, rid) do
    with {:ok, auth} <- Authority.read(caller),
         :ok <- Content.grant(auth, type),
         {:ok, record} <- RevisionReads.record(type, id),
         {:ok, _header, snapshot} <- RevisionReads.exact(record, rid) do
      if snapshot.physical do
        {:ok, {snapshot.physical.document_id, snapshot.physical.id}}
      else
        {:error, :content_integrity_error}
      end
    end
  end

  defp project_note(root, rid) do
    root
    |> Map.take([
      :actor_id,
      :inserted_at,
      :content,
      :block_id,
      :selection,
      :selected_text,
      :confirmed_at
    ])
    |> Map.merge(%{
      annotation_id: root.id,
      revision_id: rid,
      replies: Enum.map(root.replies || [], &project_reply(&1, rid))
    })
  end

  defp project_reply(reply, rid) do
    reply
    |> Map.take([:actor_id, :inserted_at, :position, :content, :annotation_id])
    |> Map.merge(%{reply_id: reply.id, revision_id: rid})
  end
end
