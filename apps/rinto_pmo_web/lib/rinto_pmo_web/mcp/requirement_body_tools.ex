defmodule RintoPMOWeb.MCP.RequirementBodyTools do
  @moduledoc false

  alias RintoPMO.Documents.RevisionDiscussion
  alias RintoPMO.Repo
  alias RintoPMO.Requirements.{Body, History, Requirement}
  alias RintoPMO.Reviews.Authority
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
    caller = Caller.requirement_caller(ctx)
    body_rev_id = args["body_revision_id"]

    Reply.run(fn ->
      do_list_annotations(caller, args["id"], body_rev_id, args["annotation_id"])
    end)
  end

  defp do_list_annotations(caller, req_id, body_rev_id, nil) do
    with {:ok, {doc_id, rev_id}} <- resolve_requirement_body(caller, req_id, body_rev_id),
         {:ok, notes} <- RevisionDiscussion.list_annotations(caller, doc_id, rev_id) do
      {:ok, %{annotations: Enum.map(notes, &project_note(&1, body_rev_id))}}
    end
  end

  defp do_list_annotations(caller, req_id, body_rev_id, aid) do
    with {:ok, {doc_id, rev_id}} <- resolve_requirement_body(caller, req_id, body_rev_id),
         {:ok, note} <- RevisionDiscussion.get_annotation(caller, doc_id, rev_id, aid) do
      {:ok, project_note(note, body_rev_id)}
    end
  end

  defp create_annotation(args, ctx) do
    caller = Caller.requirement_caller(ctx)
    body_rev_id = args["body_revision_id"]
    attrs = Map.drop(args, ~w(id body_revision_id))
    Reply.run(fn -> do_create_annotation(caller, args["id"], body_rev_id, attrs) end)
  end

  defp do_create_annotation(caller, req_id, body_rev_id, attrs) do
    with {:ok, {doc_id, rev_id}} <- resolve_requirement_body(caller, req_id, body_rev_id) do
      RevisionDiscussion.create_annotation(caller, doc_id, rev_id, attrs, error_mode: :mcp)
      |> wrap_note_result(body_rev_id)
    end
  end

  defp reply_annotation(args, ctx) do
    caller = Caller.requirement_caller(ctx)
    body_rev_id = args["body_revision_id"]
    aid = args["annotation_id"]
    attrs = Map.take(args, ["content"])
    Reply.run(fn -> do_reply_annotation(caller, args["id"], body_rev_id, aid, attrs) end)
  end

  defp do_reply_annotation(caller, req_id, body_rev_id, aid, attrs) do
    with {:ok, {doc_id, rev_id}} <- resolve_requirement_body(caller, req_id, body_rev_id) do
      RevisionDiscussion.create_reply(caller, doc_id, rev_id, aid, attrs, error_mode: :mcp)
      |> wrap_reply_result(aid, body_rev_id)
    end
  end

  defp wrap_note_result({:ok, :committed}, _rev_id), do: {:ok, %{result: "committed"}}
  defp wrap_note_result({:ok, note}, rev_id), do: {:ok, project_note(note, rev_id)}
  defp wrap_note_result(error, _rev_id), do: error

  defp wrap_reply_result({:ok, :committed}, _aid, _rev_id), do: {:ok, %{result: "committed"}}
  defp wrap_reply_result({:ok, reply}, aid, rev_id), do: {:ok, project_reply(reply, aid, rev_id)}
  defp wrap_reply_result(error, _aid, _rev_id), do: error

  defp resolve_requirement_body(caller, req_id, body_rev_id) do
    with {:ok, auth} <- Authority.read(caller),
         true <-
           Authority.allowed?(auth, Body.history_grant()) or
             Authority.allowed?(auth, Body.current_grant()) or {:error, :forbidden},
         {:ok, id} <- cast_uuid(req_id),
         %Requirement{} = req <- Repo.get(Requirement, id) do
      if is_binary(req.document_id),
        do: {:ok, {req.document_id, body_rev_id}},
        else: {:error, :content_integrity_error}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp cast_uuid(id) when is_binary(id) and byte_size(id) == 36 do
    case UUIDv7.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp cast_uuid(_), do: {:error, :not_found}

  defp project_note(root, body_rev_id) do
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
      body_revision_id: body_rev_id,
      replies: Enum.map(root.replies || [], &project_reply(&1, root.id, body_rev_id))
    })
  end

  defp project_reply(reply, root_id, body_rev_id) do
    reply
    |> Map.take([:actor_id, :inserted_at, :position, :content])
    |> Map.merge(%{
      reply_id: reply.id,
      annotation_id: root_id,
      body_revision_id: body_rev_id
    })
  end
end
