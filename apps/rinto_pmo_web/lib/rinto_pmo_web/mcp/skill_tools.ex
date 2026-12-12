defmodule RintoPMOWeb.MCP.SkillTools do
  @moduledoc false

  alias RintoPMO.Knowledge.{Input, SkillExport, SkillRevisions}
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, Reply, Schema, Tool}

  @tools [
    {"skill-create", :create, "Create a Skill or append a revision. Effective immediately.",
     false},
    {"skill-list", :list, "List one current summary per Skill, optionally filtered by labels.",
     true},
    {"skill-show", :show, "Read the current Skill or include its immutable history.", true},
    {"skill-export", :export, "Export the current Skill as SKILL.md or a base64 ZIP.", true},
    {"skill-bind_label", :bind, "Bind an existing label to a Skill without creating a revision.",
     false},
    {"skill-unbind_label", :unbind, "Remove only the specified Skill-label binding.", false}
  ]

  @keys Map.new(
          ~w(skill_id base_revision_id name summary body sources files id include_revisions
                    label_ids label_match label_id format)a,
          &{Atom.to_string(&1), &1}
        )

  @export_formats ~w(markdown archive)
  @export_default "markdown"

  def register(server) do
    tools =
      Enum.map(@tools, fn {name, operation, description, read_only?} ->
        Tool.new(name, fn args, ctx -> call(operation, args, ctx) end,
          description: description,
          input_schema: schema(operation),
          annotations: if(read_only?, do: Tool.read_only(), else: %{readOnlyHint: false})
        )
      end)

    server
    |> FastestMCP.add_middleware(&export_validation_error/2)
    |> Tool.register(tools)
  end

  # Shape validation happens before execute/3. Keep the advertised schema and
  # render its argument errors with the same application code as an invalid UUID.
  defp export_validation_error(%{method: "tools/call", target: "skill-export"} = operation, next) do
    case next.(operation) do
      {:error, %FastestMCP.Error{code: :invalid_params, details: %{schema: _}}} ->
        {:ok, %{operation | result: Reply.error(:validation_error)}}

      response ->
        response
    end
  end

  defp export_validation_error(operation, next), do: next.(operation)

  defp schema(:create) do
    file =
      Schema.object(
        %{
          "path" => Schema.string("Relative UTF-8 path, 1–512 bytes. SKILL.md is reserved."),
          "content" => Schema.string("Verbatim UTF-8 text without NUL; may be empty.")
        },
        ~w(path content)
      )

    source =
      Schema.object(
        %{
          "source_id" => Schema.uuid("Fact or Habit entry UUID."),
          "source_revision_id" => Schema.uuid("Exact revision UUID belonging to the entry.")
        },
        ~w(source_id source_revision_id)
      )

    Schema.object(
      %{
        "skill_id" => Schema.uuid("Omit for a new Skill. Requires base_revision_id for append."),
        "base_revision_id" => Schema.uuid("Required with skill_id; must still be current."),
        "name" => Schema.string("Skill name (1–512 UTF-8 bytes)."),
        "summary" => Schema.string("Standalone summary (1–2048 UTF-8 bytes)."),
        "body" => Schema.string("Nonblank UTF-8 Markdown body without NUL."),
        "files" =>
          Schema.array(
            "Complete file snapshot; [] clears. Omit to inherit on append or start empty.",
            file
          ),
        "sources" =>
          Schema.array("Exact source references used by this revision; defaults to [].", source)
      },
      ~w(name summary body)
    )
  end

  defp schema(:list) do
    Schema.object(%{
      "label_ids" =>
        Schema.array("Direct label IDs; duplicates count once.", Schema.uuid("Label UUID."),
          min_items: 1
        ),
      "label_match" =>
        Schema.enum("Requires label_ids. Defaults to all; any matches at least one.", ~w(all any))
    })
  end

  defp schema(:show) do
    Schema.object(
      %{
        "id" => Schema.uuid("Stable Skill UUID."),
        "include_revisions" =>
          Schema.boolean(
            "Include all saved revisions with bodies, files and source references, newest first."
          )
      },
      ["id"]
    )
  end

  defp schema(:export) do
    format =
      Schema.enum(
        "SKILL.md text (default) or a base64 ZIP including supporting files.",
        @export_formats
      )
      |> Map.put("default", @export_default)

    Schema.object(%{"id" => Schema.uuid("Stable Skill UUID."), "format" => format}, ["id"])
  end

  defp schema(operation) when operation in [:bind, :unbind] do
    Schema.object(
      %{"id" => Schema.uuid("Stable Skill UUID."), "label_id" => Schema.uuid("Label UUID.")},
      ~w(id label_id)
    )
  end

  defp call(operation, args, ctx) do
    input = Map.new(args, fn {key, value} -> {Map.get(@keys, key, key), value} end)
    audit = %{actor_id: Caller.actor(ctx).id, channel: "mcp"}

    Reply.run(fn ->
      result = execute(operation, input, audit)

      if operation == :list do
        KnowledgeAPI.within_budget(result, :knowledge_result_too_large,
          protocol_version: ctx.negotiated_protocol_version
        )
      else
        result
      end
    end)
  end

  defp execute(:create, input, audit), do: SkillRevisions.create(input, audit)
  defp execute(:list, input, _audit), do: SkillRevisions.list(input)
  defp execute(:show, input, _audit), do: SkillRevisions.show(input)

  defp execute(:export, input, _audit) do
    with {:ok, %{id: id, format: format}} <-
           Input.parse(input,
             id: :id,
             format: {:default, {:enum, @export_formats}, @export_default}
           ),
         {:ok, skill} <- SkillRevisions.show(%{id: id}),
         {:ok, export} <- SkillExport.render(skill, format) do
      {:ok, Map.merge(export, Map.take(skill, [:id, :revision_id]))}
    end
  end

  defp execute(operation, input, audit),
    do: Reply.label_write(SkillRevisions.label(operation, input, audit))
end
