defmodule RintoPMOWeb.MCP.RequirementTools do
  @moduledoc """
  Reading and refining requirements.

  The list uses the same requirement filters and daily allocations as REST.
  Write tools delegate hierarchy, lifecycle and capacity decisions to the context.
  """

  alias RintoPMO.References
  alias RintoPMO.References.Reference
  alias RintoPMO.Requirements
  alias RintoPMO.Requirements.{Requirement, Scheduling}

  alias RintoPMOWeb.MCP.{
    Caller,
    Reply,
    RequirementBodyTools,
    RequirementTrackingTools,
    Schema,
    Tool
  }

  alias RintoPMOWeb.V1.{RequirementFilter, RequirementJSON, RequirementScheduleParams}

  @statuses Enum.map(Requirement.statuses(), &Atom.to_string/1)
  @summary_fields ~w(id parent_id title status status_sequence priority child_count updated_at
                     tracking planned_start_on allocations)

  @doc false
  def register(server) do
    server
    |> Tool.register(tools())
    |> Tool.register(RequirementBodyTools.tools())
    |> RequirementTrackingTools.register()
  end

  @doc false
  def tools do
    [
      Tool.new("requirement-list", &__MODULE__.requirement_list/2,
        title: "List requirements",
        description:
          "Lists unarchived requirements with their canonical URIs. Filters intersect before " <>
            "sorting and pagination. Schedule dates match actual allocations, not requested " <>
            "start dates. Supply both bounds (the same date for one day); without them, " <>
            "the list also includes backlog. Each requirement appears at most once.",
        input_schema: Schema.object(list_properties()),
        annotations: Tool.read_only()
      ),
      Tool.new("requirement-create", &__MODULE__.requirement_create/2,
        title: "Create a requirement",
        description:
          "Creates a requirement in backlog, either a root or under an open parent. " <>
            "`priority` is 1 (highest) to 5.",
        input_schema:
          Schema.object(
            %{
              "parent_id" => Schema.uuid("The open requirement to create a child under"),
              "title" => Schema.string("What the requirement is"),
              "description" => Schema.string("The requirement as Markdown"),
              "priority" => Schema.integer("1 highest to 5", minimum: 1, maximum: 5)
            },
            ["title"]
          )
      ),
      Tool.new("requirement-update", &__MODULE__.requirement_update/2,
        title: "Update a requirement",
        description:
          "Changes only a requirement's title, description or priority. Use requirement-transition for state changes.",
        input_schema:
          Schema.object(
            %{
              "id" => Schema.uuid("The requirement's id"),
              "title" => Schema.string("Replacement title"),
              "description" => Schema.string("Replacement description as Markdown"),
              "priority" => Schema.integer("1 highest to 5", minimum: 1, maximum: 5),
              "base_body_revision_id" =>
                Schema.uuid("Exact body version read before editing a dedicated requirement"),
              "expected_legacy_body" =>
                Schema.object(
                  %{
                    "title" => Schema.string("Original title"),
                    "description" => Schema.string("Original description")
                  },
                  ["title", "description"]
                )
            },
            ["id"]
          )
      ),
      Tool.new("requirement-schedule", &__MODULE__.requirement_schedule/2,
        title: "Add a leaf requirement to the schedule",
        description:
          "Adds one estimated, open leaf without changing its status. With no date, starts " <>
            "looking for capacity from the current PMO business date. Inspect added_count " <>
            "and skipped: an already scheduled, unestimated or no-capacity leaf is not added.",
        input_schema:
          Schema.object(
            %{
              "id" => Schema.uuid("Leaf requirement ID"),
              "planned_start_on" => Schema.date("Earliest start date (optional, YYYY-MM-DD)")
            },
            ["id"]
          ),
        annotations: %{readOnlyHint: false, destructiveHint: false, idempotentHint: true}
      ),
      Tool.new("requirement-bind_multica_issue", &__MODULE__.bind_requirement_issue/2,
        title: "Bind a Multica issue to a requirement",
        description:
          "Registers an existing Multica issue UUID and its workspace slug against a PMO " <>
            "requirement. Retrying the same ID pair returns the same IDs without changing " <>
            "the stored workspace. Does not contact Multica.",
        input_schema:
          Schema.object(
            %{
              "requirement_id" => Schema.uuid("The PMO requirement's UUID"),
              "issue_id" => Schema.uuid("The Multica issue UUID, not its issue number or URL"),
              "workspace_slug" =>
                Schema.string("The issue's Multica workspace slug, not its hostname or URL")
            },
            ["requirement_id", "issue_id", "workspace_slug"]
          ),
        annotations: %{readOnlyHint: false, destructiveHint: false, idempotentHint: true}
      )
    ]
  end

  defp list_properties do
    %{
      "parent_id" => Schema.string("Direct parent UUID, none for roots, all levels by default"),
      "name" => Schema.string("Case-insensitive substring of the title"),
      "status" => status_schema(),
      "priority" => Schema.integer("Only this priority (1 is highest)", minimum: 1, maximum: 5),
      "label_ids" => Schema.string("Comma-separated requirement label UUIDs (up to 50)"),
      "label_match" => Schema.enum("Match any or all of the labels (default any)", ~w(any all)),
      "sort" =>
        Schema.enum(
          "Order: newest created by default, updated or highest priority",
          ~w(created updated priority)
        ),
      "limit" => Schema.integer("Maximum number of matches", minimum: 1, maximum: 100),
      "offset" =>
        Schema.integer("Skip this many matches; requires limit",
          minimum: 0,
          maximum: 2_147_483_647
        ),
      "scheduled_from" => Schema.date("First actual allocation date (inclusive)"),
      "scheduled_to" => Schema.date("Last actual allocation date (inclusive)")
    }
  end

  defp status_schema do
    single = Schema.enum("Requirement lifecycle status", @statuses)

    %{
      "description" => "One lifecycle status or a non-empty array; match any listed status",
      "anyOf" => [
        single,
        Schema.array("Match any of these statuses", single,
          min_items: 1,
          max_items: length(@statuses)
        )
      ]
    }
  end

  @doc false
  def requirement_list(args, _ctx) do
    Reply.run(fn ->
      with {:ok, filters} <- RequirementFilter.parse_mcp_list(list_params(args)),
           {:ok, window} <- RequirementScheduleParams.list_window(args),
           {:ok, rows} <- summary_rows(filters, window) do
        {:ok, %{requirements: rows}}
      end
    end)
  end

  defp list_params(args) do
    # REST receives query strings; MCP's integer arguments are validated by its schema.
    args
    |> Map.put_new("parent_id", "all")
    |> Enum.map(fn {key, value} ->
      {key, if(is_integer(value), do: Integer.to_string(value), else: value)}
    end)
    |> Map.new()
  end

  defp summary_rows(filters, window) do
    {filters, allocations} = schedule_filter(filters, window)

    with {:ok, requirements} <- Requirements.checked_search(filters) do
      %{data: rows} =
        RequirementJSON.index(%{requirements: requirements, allocations: allocations})

      {:ok,
       Enum.map(rows, fn row ->
         reference = %Reference{type: "requirement", key: row.id}

         row
         |> Reply.as_json()
         |> Map.take(@summary_fields)
         |> Map.put("uri", References.to_uri(reference))
       end)}
    end
  end

  defp schedule_filter(filters, nil), do: {filters, nil}

  defp schedule_filter(filters, {from, to}) do
    allocations = Scheduling.by_requirement(from, to)
    {Map.put(filters, :requirement_ids, Map.keys(allocations)), allocations}
  end

  @doc false
  def requirement_schedule(%{"id" => id} = args, _ctx) do
    Reply.run(fn -> Scheduling.request_leaf(id, Map.delete(args, "id")) end)
  end

  @doc false
  def requirement_create(args, ctx) do
    Reply.run(fn ->
      with :ok <- RequirementFilter.validate_creation_parent(args["parent_id"]),
           {:ok, receipt} <- Requirements.create_requirement(Caller.requirement_caller(ctx), args),
           do: {:ok, Reply.as_json(receipt)}
    end)
  end

  @doc false
  def requirement_update(%{"id" => _} = args, _ctx) when map_size(args) == 1,
    do:
      Reply.input_error(
        "nothing to update: pass title, description or priority to change a requirement"
      )

  def requirement_update(%{"id" => id} = args, ctx) do
    Reply.run(fn ->
      case Requirements.update_requirement(
             Caller.requirement_caller(ctx),
             id,
             Map.delete(args, "id")
           ) do
        {:ok, receipt} -> {:ok, Reply.as_json(receipt)}
        {:error, :stale_requirement_body} -> Reply.structured_error(:stale_requirement_body)
        error -> error
      end
    end)
  end

  @doc false
  def bind_requirement_issue(
        %{"requirement_id" => requirement_id, "issue_id" => issue_id, "workspace_slug" => slug},
        _ctx
      ) do
    Reply.run(fn -> Requirements.bind_requirement_issue(requirement_id, issue_id, slug) end)
  end
end
