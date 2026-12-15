defmodule RintoPMOWeb.MCP.CaseTools do
  @moduledoc false

  alias RintoPMO.Knowledge.Cases.Input
  alias RintoPMOWeb.CaseAPI
  alias RintoPMOWeb.MCP.{Caller, Capabilities, Reply, Schema, Tool}

  @sharing " Only record a decision you participated in. Confirm attribution and permission to retain minimal summaries and pins for all Case readers permanently. No transcripts, chat IDs, secrets or private links. Never infer a human decision from blanket approval. Historical versions remain readable."
  @tools [
    {:register, "case-register",
     "Record one engineering decision, not a rule. No Issue or Habit required." <> @sharing},
    {:revise, "case-revise",
     "Correct the current snapshot with a note. Use a new Case for a new decision. Requires case-show." <>
       @sharing},
    {:list, "case-list",
     "Find current Cases by nonempty Property option IDs (all by default), optional literal q and paired workspace_id/issue_id. Continue until next_cursor is null."},
    {:show, "case-show",
     "Read the current or an exact Case revision. Original sources require separate access; never substitute a newer version."},
    {:history, "case-history",
     "Page through a Case's immutable revision directory, newest first."},
    {:forward, "habit-list_cases",
     "Page through exact evidence for a Habit revision. Compare its actual base separately. Requires habit-show and case-show."},
    {:reverse, "case-list_habit_revisions",
     "Page through citations of case_revision_id, or omit it with all_versions=true. Requires habit-show and case-show."}
  ]

  def register(server) do
    tools =
      for {op, name, description} <- @tools do
        Tool.new(name, fn args, ctx -> call(op, args, ctx) end,
          description: description,
          input_schema: object(Input.fields(op)),
          annotations:
            if(op in [:register, :revise], do: %{readOnlyHint: false}, else: Tool.read_only())
        )
      end

    Tool.register(server, tools)
  end

  defp call(op, args, ctx) do
    Reply.run(fn ->
      with :ok <- authorize(op, ctx) do
        CaseAPI.call(op, args, Caller.actor(ctx).id, "mcp", sources(ctx))
      end
    end)
  end

  defp sources(ctx) do
    for {kind, tool} <- [
          {"draft_book", "draft_book-show_document"},
          {"document", "document-get_content"}
        ],
        Capabilities.tool_available?(ctx, tool),
        do: kind
  end

  def authorize(operation, ctx) do
    if Enum.all?(dependencies(operation), &Capabilities.tool_available?(ctx, &1)),
      do: :ok,
      else: {:error, :case_forbidden}
  end

  defp dependencies(op) when op in [:revise, :habit_register], do: ~w(case-show)
  defp dependencies(op) when op in [:forward, :reverse], do: ~w(case-show habit-show)
  defp dependencies(:propose_correction), do: ~w(case-show habit-show habit-list_cases)
  defp dependencies(_), do: []

  def citations do
    Schema.array(
      "Explicit full set of exact Case revisions with proposal-specific impact. [] clears. Omit to compare text only and inherit confirmed evidence only on new text.",
      object(Input.citation_fields()),
      max_items: 32
    )
  end

  defp object(fields) do
    required = for {key, spec} <- fields, not match?({:optional, _}, spec), do: key

    Schema.object(
      Map.new(fields, fn {key, spec} -> {key, shape(spec, key)} end),
      Enum.sort(required)
    )
  end

  defp shape({:optional, s}, k), do: shape(s, k)

  defp shape({:ids, type, max}, k),
    do: Schema.array(k, shape(type, k), min_items: 1, max_items: max)

  defp shape({:rows, type}, k), do: Schema.array(k, row(type), min_items: 1, max_items: 12)
  defp shape(%Range{first: a, last: b}, k), do: Schema.integer(k, minimum: a, maximum: b)
  defp shape(s, _) when is_map(s), do: object(s)
  defp shape([true], k), do: %{"type" => "boolean", "enum" => [true], "description" => k}
  defp shape([true, false], k), do: Schema.boolean(k, nil)

  defp shape([nil | values], k),
    do: Map.put(Schema.nullable(Schema.enum(k, values)), "enum", [nil | values])

  defp shape(values, k) when is_list(values), do: Schema.enum(k, values)

  defp shape(:time, _),
    do: Schema.nullable(Schema.string("RFC3339, up to microseconds or null for unknown"))

  defp shape(:actor, _),
    do: Schema.string("Local actor UUID or explicit human for the installation owner")

  defp shape(:key, _),
    do: Schema.string("Stable key, 1-64 ASCII letters, digits, hyphens or underscores")

  defp shape(:request_id, _),
    do: Schema.string("Idempotency key, up to 128 bytes; retry unchanged")

  defp shape(:cursor, _), do: Schema.string("Previous next_cursor for this target and filter")
  defp shape(:id, k), do: Schema.uuid(k)
  defp shape(n, k) when is_integer(n), do: Schema.string("#{k}, nonblank, up to #{n} UTF-8 bytes")

  defp row(:option), do: object(%{"key" => :key, "summary" => 512, "tradeoff" => 1024})

  defp row(:reason) do
    variants(%{"key" => :key}, [
      {"stated", %{"actor_id" => :actor, "source_key" => :key, "text" => 1024}},
      {"inferred", %{"text" => 1024}},
      {"unknown", %{}}
    ])
  end

  defp row(:source) do
    pin = %{"anchor" => {:optional, 128}}
    issue = Map.merge(pin, %{"workspace_id" => :id, "issue_id" => :id})
    safe = 1..9_007_199_254_740_991

    variants(%{"key" => :key, "purpose" => ~w(conditions options decision), "summary" => 1024}, [
      {"discussion", %{}},
      {"issue", Map.put(issue, "description_revision", safe)},
      {"issue", Map.merge(issue, %{"comment_id" => :id, "comment_revision" => safe})},
      {"draft_book",
       Map.merge(pin, %{
         "draft_book_id" => :id,
         "document_id" => :id,
         "version" => 1..2_147_483_647
       })},
      {"document", Map.merge(pin, %{"document_id" => :id, "revision_id" => :id})},
      {"external", Map.merge(pin, %{"record_key" => 128, "record_version" => 128})}
    ])
  end

  defp variants(base, rows) do
    %{
      "oneOf" =>
        Enum.map(rows, fn {kind, fields} ->
          object(Map.merge(base, fields) |> Map.put("kind", [kind]))
        end)
    }
  end
end
