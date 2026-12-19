defmodule RintoPMOWeb.MCP.CaseTools do
  @moduledoc """
  MCP tool definitions for PMO Cases (17 tools; permanent deletion is
  deliberately excluded from MCP and restricted to human Web REST).
  """

  alias RintoPMO.Cases
  alias RintoPMO.Cases.{Input, Reads}
  alias RintoPMOWeb.KnowledgeAPI
  alias RintoPMOWeb.MCP.{Caller, Capabilities, CaseContextBudget, Reply, Schema, Tool}

  @write_hints %{readOnlyHint: false}
  @idempotent_write_hints %{readOnlyHint: false, destructiveHint: false, idempotentHint: true}

  @spec register(FastestMCP.Server.t()) :: FastestMCP.Server.t()
  def register(server) do
    Tool.register(server, tools())
  end

  defp tools do
    [
      Tool.new("case-list", &__MODULE__.list/2,
        description:
          "List Case summaries ordered by creation time and ID descending. Does not accept q (use case-search). Includes pending-delete cases by default.",
        input_schema: list_schema(false),
        annotations: Tool.read_only()
      ),
      Tool.new("case-search", &__MODULE__.search/2,
        description:
          "Case-insensitive literal substring search across Case title, conditions, options, decision, and rationale (not sources). Includes pending-delete cases by default.",
        input_schema: list_schema(true),
        annotations: Tool.read_only()
      ),
      Tool.new("case-show", &__MODULE__.show/2,
        description:
          "Read one Case detail (with recent correction summary and up to 20 direct label IDs), or paginate correction history (section=edits) or full direct labels (section=labels).",
        input_schema: show_schema(),
        annotations: Tool.read_only()
      ),
      Tool.new("case-context", &__MODULE__.context/2,
        description:
          "List Case summaries linked to one Fact or Habit (may expose complete short decisions; does not grant case-show). Requires corresponding knowledge read access (show tool or resource template).",
        input_schema: context_schema(),
        annotations: Tool.read_only()
      ),
      Tool.new("case-links", &__MODULE__.links/2,
        description:
          "List structured link metadata (edges, direction, target IDs, and status flags only—no peer body or title) from one Case for a single target_kind. Requires Case detail read and target read access.",
        input_schema: links_schema(),
        annotations: Tool.read_only()
      ),
      Tool.new("case-register", &__MODULE__.register_case/2,
        description:
          "Register a new Case record representing a made engineering decision (does not create links or labels; editable JSON max 12,288 UTF-8 bytes; idempotent per actor + request_id).",
        input_schema: register_schema(),
        annotations: @write_hints
      ),
      Tool.new("case-update", &__MODULE__.update_case/2,
        description:
          "Correct factual/recording mistakes on an existing Case in place using expected_seq and a correction_note (<= 300 UTF-8 bytes). For changed decisions, register a new Case and link it instead.",
        input_schema: update_schema(),
        annotations: @write_hints
      ),
      Tool.new("case-void", &__MODULE__.void_case/2,
        description:
          "Mark any existing Case as pending delete (idempotent; preserves original marker metadata; does not delete, unlink, or freeze edits).",
        input_schema: Schema.object(%{"id" => Schema.uuid("Case UUID.")}, ["id"]),
        annotations: @idempotent_write_hints
      ),
      Tool.new("case-unvoid", &__MODULE__.unvoid_case/2,
        description:
          "Clear the pending-delete mark on a Case using expected_seq (idempotent when already unmarked; returns 409 case_seq_conflict if re-marked at a newer seq; does not delete).",
        input_schema:
          Schema.object(
            %{
              "id" => Schema.uuid("Case UUID."),
              "expected_seq" => Schema.integer("Current Case sequence number.", minimum: 1)
            },
            ~w(id expected_seq)
          ),
        annotations: @idempotent_write_hints
      ),
      Tool.new("case-link_fact", &__MODULE__.link_fact/2,
        description:
          "Link a Case to an unarchived Fact (whole record, not one revision). Requires Fact read access.",
        input_schema: knowledge_link_schema("Fact"),
        annotations: @idempotent_write_hints
      ),
      Tool.new("case-unlink_fact", &__MODULE__.unlink_fact/2,
        description:
          "Remove a Case-to-Fact link (allowed for archived Facts). Requires Fact read access.",
        input_schema: knowledge_link_schema("Fact"),
        annotations: @idempotent_write_hints
      ),
      Tool.new("case-link_habit", &__MODULE__.link_habit/2,
        description:
          "Link a Case to an unarchived Habit (whole record, not one revision). Requires Habit read access.",
        input_schema: knowledge_link_schema("Habit"),
        annotations: @idempotent_write_hints
      ),
      Tool.new("case-unlink_habit", &__MODULE__.unlink_habit/2,
        description:
          "Remove a Case-to-Habit link (allowed for archived Habits). Requires Habit read access.",
        input_schema: knowledge_link_schema("Habit"),
        annotations: @idempotent_write_hints
      ),
      Tool.new("case-link_case", &__MODULE__.link_case/2,
        description:
          "Create a directed supplements or replaces link from a newer Case (id) to an existing Case (target_id). Requires Case detail read access.",
        input_schema: case_link_schema(),
        annotations: @idempotent_write_hints
      ),
      Tool.new("case-unlink_case", &__MODULE__.unlink_case/2,
        description:
          "Remove an exact directed supplements or replaces link between two Cases. Requires Case detail read access.",
        input_schema: case_link_schema(),
        annotations: @idempotent_write_hints
      ),
      Tool.new("case-bind_label", &__MODULE__.bind_label/2,
        description:
          "Bind one existing catalogue label ID to a Case without creating labels or exposing label catalogue metadata.",
        input_schema: label_link_schema(),
        annotations: @idempotent_write_hints
      ),
      Tool.new("case-unbind_label", &__MODULE__.unbind_label/2,
        description: "Remove one direct label binding from a Case.",
        input_schema: label_link_schema(),
        annotations: @idempotent_write_hints
      )
    ]
  end

  # -- Handlers --

  @doc false
  def list(args, ctx) do
    Reply.run(fn ->
      with {:ok, filters} <- Input.parse_list_filters(args, :list),
           {:ok, page} <- Reads.list_entries(filters, :list) do
        CaseContextBudget.fit_page(page, serializer_opts(ctx))
      end
    end)
  end

  @doc false
  def search(args, ctx) do
    Reply.run(fn ->
      with {:ok, filters} <- Input.parse_list_filters(args, :search),
           {:ok, page} <- Reads.list_entries(filters, :search) do
        CaseContextBudget.fit_page(page, serializer_opts(ctx))
      end
    end)
  end

  @doc false
  def show(args, ctx) do
    Reply.run(fn ->
      allowed = MapSet.new(~w(id section cursor limit))

      case unexpected_keys(args, allowed) do
        [] -> do_show(args, ctx)
        keys -> Input.invalid("fields", "contains unexpected field(s): #{Enum.join(keys, ", ")}")
      end
    end)
  end

  defp do_show(%{"id" => id} = args, ctx) do
    case Map.get(args, "section") do
      nil ->
        if Map.has_key?(args, "cursor") or Map.has_key?(args, "limit") do
          Input.invalid("section", "cursor and limit require section=edits or section=labels")
        else
          Cases.show(id)
          |> KnowledgeAPI.within_budget(:case_result_too_large, serializer_opts(ctx))
        end

      "edits" ->
        pagination = Map.take(args, ~w(cursor limit))

        with {:ok, page} <- Reads.list_edits_entries(id, pagination) do
          CaseContextBudget.fit_page(page, serializer_opts(ctx))
        end

      "labels" ->
        pagination = Map.take(args, ~w(cursor limit))

        with {:ok, page} <- Reads.list_labels_entries(id, pagination) do
          CaseContextBudget.fit_page(page, serializer_opts(ctx))
        end

      _other ->
        Input.invalid("section", "must be edits or labels")
    end
  end

  defp do_show(_args, _ctx), do: Input.invalid("id", "is required")

  @doc false
  def context(args, ctx) do
    Reply.run(fn ->
      allowed = MapSet.new(~w(kind id include_revisions cursor limit))

      with :ok <- check_keys(args, allowed),
           {:ok, kind, type} <- parse_knowledge_kind(Map.get(args, "kind")),
           :ok <- require_knowledge_read(ctx, kind),
           {:ok, include_revisions?} <- parse_optional_boolean(Map.get(args, "include_revisions")),
           {:ok, page} <-
             Reads.list_for_knowledge_entries(
               type,
               Map.get(args, "id"),
               Map.take(args, ~w(cursor limit)),
               surface: :mcp,
               include_revisions: include_revisions?
             ) do
        CaseContextBudget.fit_page(page, serializer_opts(ctx))
      end
    end)
  end

  @doc false
  def links(args, ctx) do
    Reply.run(fn ->
      allowed = MapSet.new(~w(id target_kind cursor limit))

      with :ok <- check_keys(args, allowed),
           {:ok, target_kind} <- Input.parse_target_kind(Map.get(args, "target_kind")),
           :ok <- require_case_read(ctx),
           :ok <- require_target_read(ctx, target_kind),
           {:ok, page} <-
             Reads.list_links_entries(
               Map.get(args, "id"),
               target_kind,
               Map.take(args, ~w(cursor limit)),
               surface: :mcp
             ) do
        CaseContextBudget.fit_page(page, serializer_opts(ctx))
      end
    end)
  end

  @doc false
  def register_case(args, ctx) do
    Reply.run(fn -> Cases.register(args, mcp_audit(ctx)) end)
  end

  @doc false
  def update_case(args, ctx) do
    Reply.run(fn ->
      id = Map.get(args, "id")
      payload = Map.delete(args, "id")
      Cases.update(id, payload, mcp_audit(ctx))
    end)
  end

  @doc false
  def void_case(args, ctx) do
    Reply.run(fn ->
      with :ok <- check_keys(args, MapSet.new(["id"])) do
        Cases.void(Map.get(args, "id"), mcp_audit(ctx))
      end
    end)
  end

  @doc false
  def unvoid_case(args, ctx) do
    Reply.run(fn ->
      with :ok <- check_keys(args, MapSet.new(~w(id expected_seq))) do
        Cases.unvoid(Map.get(args, "id"), Map.get(args, "expected_seq"), mcp_audit(ctx))
      end
    end)
  end

  @doc false
  def link_fact(args, ctx), do: do_link_knowledge(args, ctx, "fact", :fact)

  @doc false
  def unlink_fact(args, ctx), do: do_unlink_knowledge(args, ctx, "fact", :fact)

  @doc false
  def link_habit(args, ctx), do: do_link_knowledge(args, ctx, "habit", :habit)

  @doc false
  def unlink_habit(args, ctx), do: do_unlink_knowledge(args, ctx, "habit", :habit)

  @doc false
  def link_case(args, ctx) do
    Reply.run(fn ->
      with :ok <- check_keys(args, MapSet.new(~w(id target_id kind))),
           :ok <- require_case_read(ctx) do
        Cases.link_case(
          Map.get(args, "id"),
          Map.get(args, "target_id"),
          Map.get(args, "kind"),
          mcp_audit(ctx)
        )
      end
    end)
  end

  @doc false
  def unlink_case(args, ctx) do
    Reply.run(fn ->
      with :ok <- check_keys(args, MapSet.new(~w(id target_id kind))),
           :ok <- require_case_read(ctx) do
        Cases.unlink_case(
          Map.get(args, "id"),
          Map.get(args, "target_id"),
          Map.get(args, "kind"),
          mcp_audit(ctx)
        )
      end
    end)
  end

  @doc false
  def bind_label(args, ctx) do
    Reply.run(fn ->
      with :ok <- check_keys(args, MapSet.new(~w(id label_id))),
           {:ok, id} <- Input.parse_uuid(Map.get(args, "id"), "id"),
           {:ok, label_id} <- Input.parse_uuid(Map.get(args, "label_id"), "label_id"),
           {:ok, %{bound: bound}} <- Cases.bind_label_with_status(id, label_id, mcp_audit(ctx)) do
        {:ok, %{id: id, label_id: label_id, changed: bound}}
      end
    end)
  end

  @doc false
  def unbind_label(args, ctx) do
    Reply.run(fn ->
      with :ok <- check_keys(args, MapSet.new(~w(id label_id))),
           {:ok, id} <- Input.parse_uuid(Map.get(args, "id"), "id"),
           {:ok, label_id} <- Input.parse_uuid(Map.get(args, "label_id"), "label_id"),
           {:ok, %{unbound: unbound}} <- Cases.unbind_label(id, label_id, mcp_audit(ctx)) do
        {:ok, %{id: id, label_id: label_id, changed: unbound}}
      end
    end)
  end

  defp do_link_knowledge(args, ctx, kind_str, type) do
    Reply.run(fn ->
      with :ok <- check_keys(args, MapSet.new(~w(id target_id))),
           :ok <- require_knowledge_read(ctx, kind_str) do
        Cases.link_knowledge(
          Map.get(args, "id"),
          type,
          Map.get(args, "target_id"),
          mcp_audit(ctx)
        )
      end
    end)
  end

  defp do_unlink_knowledge(args, ctx, kind_str, type) do
    Reply.run(fn ->
      with :ok <- check_keys(args, MapSet.new(~w(id target_id))),
           :ok <- require_knowledge_read(ctx, kind_str) do
        Cases.unlink_knowledge(
          Map.get(args, "id"),
          type,
          Map.get(args, "target_id"),
          mcp_audit(ctx)
        )
      end
    end)
  end

  # -- Dependent runtime authorization checks (run before any DB lookup) --

  defp require_case_read(ctx) do
    if Capabilities.tool_available?(ctx, "case-show") or
         Capabilities.resource_template_available?(ctx, "rinto://case/{id}") do
      :ok
    else
      {:error, :forbidden}
    end
  end

  defp require_knowledge_read(ctx, kind) when kind in ["fact", "habit"] do
    if Capabilities.tool_available?(ctx, "#{kind}-show") or
         Capabilities.resource_template_available?(ctx, "rinto://#{kind}/{id}") do
      :ok
    else
      {:error, :forbidden}
    end
  end

  defp require_target_read(_ctx, "case"), do: :ok
  defp require_target_read(ctx, kind), do: require_knowledge_read(ctx, kind)

  defp parse_knowledge_kind("fact"), do: {:ok, "fact", :fact}
  defp parse_knowledge_kind("habit"), do: {:ok, "habit", :habit}
  defp parse_knowledge_kind(_), do: Input.invalid("kind", "must be fact or habit")

  defp parse_optional_boolean(nil), do: {:ok, false}
  defp parse_optional_boolean(v) when is_boolean(v), do: {:ok, v}
  defp parse_optional_boolean(_), do: Input.invalid("include_revisions", "must be a boolean")

  defp check_keys(args, allowed) do
    case unexpected_keys(args, allowed) do
      [] -> :ok
      keys -> Input.invalid("fields", "contains unexpected field(s): #{Enum.join(keys, ", ")}")
    end
  end

  defp unexpected_keys(args, allowed) do
    args |> Map.keys() |> Enum.reject(&MapSet.member?(allowed, &1)) |> Enum.sort()
  end

  defp mcp_audit(ctx), do: %{actor_id: Caller.actor(ctx).id, channel: "mcp"}

  defp serializer_opts(ctx),
    do: [protocol_version: ctx.negotiated_protocol_version, server: ctx.server]

  # -- Input JSON Schemas --

  defp list_schema(require_q?) do
    base = %{
      "pending_delete" =>
        Schema.boolean(
          "Filter by pending-delete mark. Omit to include both marked and unmarked cases.",
          nil
        ),
      "label_ids" =>
        Schema.array("1 to 50 direct label UUIDs (deduplicated).", Schema.uuid("Label UUID."),
          min_items: 1,
          max_items: 50
        ),
      "label_match" => Schema.enum("Requires label_ids. Defaults to all.", ~w(all any)),
      "cursor" => Schema.string("Opaque pagination cursor from the previous page."),
      "limit" => Schema.integer("Page size (1 to 50, default 20).", minimum: 1, maximum: 50)
    }

    if require_q? do
      Schema.object(
        Map.put(
          base,
          "q",
          Schema.string("Required literal substring query (1 to 256 UTF-8 bytes after trim).")
        ),
        ["q"]
      )
    else
      Schema.object(base)
    end
  end

  defp show_schema do
    Schema.object(
      %{
        "id" => Schema.uuid("Case UUID."),
        "section" =>
          Schema.enum(
            "Optional sub-page: edits (correction history) or labels (direct labels).",
            ~w(edits labels)
          ),
        "cursor" => Schema.string("Opaque cursor (only with section=edits or section=labels)."),
        "limit" =>
          Schema.integer("Page size (1 to 50, only with section=edits or section=labels).",
            minimum: 1,
            maximum: 50
          )
      },
      ["id"]
    )
  end

  defp context_schema do
    Schema.object(
      %{
        "kind" => Schema.enum("Knowledge record kind.", ~w(fact habit)),
        "id" => Schema.uuid("Fact or Habit UUID."),
        "include_revisions" =>
          Schema.boolean(
            "False (default) requires a current effective unarchived record; true checks historical visibility."
          ),
        "cursor" => Schema.string("Opaque pagination cursor."),
        "limit" => Schema.integer("Page size (1 to 50, default 20).", minimum: 1, maximum: 50)
      },
      ~w(kind id)
    )
  end

  defp links_schema do
    Schema.object(
      %{
        "id" => Schema.uuid("Case UUID."),
        "target_kind" => Schema.enum("Single linked peer kind to list.", ~w(fact habit case)),
        "cursor" => Schema.string("Opaque pagination cursor."),
        "limit" => Schema.integer("Page size (1 to 50, default 20).", minimum: 1, maximum: 50)
      },
      ~w(id target_kind)
    )
  end

  defp editable_properties do
    %{
      "title" => Schema.string("Case title (non-blank, max 240 UTF-8 bytes)."),
      "conditions" => Schema.string("Key constraints and context at decision time."),
      "options" =>
        Schema.array("1 to 12 considered options.", Schema.string("Option description."),
          min_items: 1,
          max_items: 12
        ),
      "decision" => Schema.string("The decision made."),
      "rationale" => Schema.string("Why this decision was made."),
      "decided_by" =>
        Schema.object(
          %{
            "mode" => Schema.enum("Decision attribution mode.", ~w(human agent joint)),
            "people" =>
              Schema.array(
                "Actual decision makers (deduplicated; must match mode).",
                Schema.object(
                  %{
                    "kind" => Schema.enum("Actor kind.", ~w(human agent)),
                    "label" => Schema.string("Recognizable name or title."),
                    "actor_id" => Schema.nullable(Schema.uuid("Optional known PMO Actor UUID."))
                  },
                  ~w(kind label)
                ),
                min_items: 1
              ),
            "basis" =>
              Schema.object(
                %{
                  "source_index" =>
                    Schema.integer("1-based index into sources[] supporting attribution.",
                      minimum: 1
                    ),
                  "note" =>
                    Schema.string("Explains which specific trade-off was decided by whom.")
                },
                ~w(source_index note)
              )
          },
          ~w(mode people basis)
        ),
      "sources" =>
        Schema.array(
          "1 to 12 traceable source references with fixed versions.",
          Schema.object(
            %{
              "kind" =>
                Schema.enum(
                  "Source kind.",
                  ~w(document fact habit draft issue comment code chat external)
                ),
              "locator" => Schema.string("Stable object or conversation locator."),
              "version" =>
                Schema.string("Fixed version, revision ID, commit SHA, or fingerprint@UTC.")
            },
            ~w(kind locator version)
          ),
          min_items: 1,
          max_items: 12
        )
    }
  end

  defp register_schema do
    props =
      Map.put(
        editable_properties(),
        "request_id",
        Schema.uuid("Client-generated UUID idempotency key.")
      )

    Schema.object(
      props,
      ~w(title conditions options decision rationale decided_by sources request_id)
    )
  end

  defp update_schema do
    Schema.object(
      %{
        "id" => Schema.uuid("Case UUID."),
        "expected_seq" => Schema.integer("Current Case sequence number.", minimum: 1),
        "patch" => Schema.object(editable_properties()),
        "correction_note" =>
          Schema.string("Non-blank summary of what was corrected (max 300 UTF-8 bytes).")
      },
      ~w(id expected_seq patch correction_note)
    )
  end

  defp knowledge_link_schema(label) do
    Schema.object(
      %{
        "id" => Schema.uuid("Case UUID."),
        "target_id" => Schema.uuid("#{label} UUID.")
      },
      ~w(id target_id)
    )
  end

  defp case_link_schema do
    Schema.object(
      %{
        "id" => Schema.uuid("Newer Case UUID (from_id)."),
        "target_id" => Schema.uuid("Existing Case UUID (to_id)."),
        "kind" => Schema.enum("Directed relation kind.", ~w(supplements replaces))
      },
      ~w(id target_id kind)
    )
  end

  defp label_link_schema do
    Schema.object(
      %{
        "id" => Schema.uuid("Case UUID."),
        "label_id" => Schema.uuid("Existing catalogue label UUID.")
      },
      ~w(id label_id)
    )
  end
end
