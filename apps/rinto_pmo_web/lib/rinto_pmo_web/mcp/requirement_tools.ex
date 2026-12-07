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
  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.{Caller, Reply, RequirementTrackingTools, Schema, Tool}
  alias RintoPMOWeb.V1.{RequirementFilter, RequirementJSON, RequirementScheduleParams}

  @statuses Enum.map(Requirement.statuses(), &Atom.to_string/1)
  @summary_fields ~w(id project_id parent_id title status status_sequence priority child_count updated_at
                     tracking planned_start_on allocations)

  @doc false
  def register(server), do: Tool.register(server, tools() ++ RequirementTrackingTools.tools())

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
      Tool.new("requirement_show", &__MODULE__.requirement_show/2,
        title: "Show a requirement",
        description:
          "Shows one requirement in full, with its workload, its documents and its " <>
            "place in the hierarchy.",
        input_schema: Schema.object(%{"id" => Schema.uuid("The requirement's id")}, ["id"]),
        annotations: Tool.read_only()
      ),
      Tool.new("requirement-create", &__MODULE__.requirement_create/2,
        title: "Create a requirement",
        description:
          "Creates a requirement in waiting_analysis, as a project's root or under an open parent. " <>
            "Pass exactly one of `project_slug` and `parent_id`; a child inherits its " <>
            "parent's project. `priority` is 1 (highest) to 5.",
        input_schema:
          Schema.object(
            %{
              "project_slug" => Schema.string("The project to create a root in"),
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
              "priority" => Schema.integer("1 highest to 5", minimum: 1, maximum: 5)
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
      Tool.new("bind_requirement_issue", &__MODULE__.bind_requirement_issue/2,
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
      "project_slug" => Schema.string("Only this project's requirements"),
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
      project = scoped_project(args)

      with {:ok, filters} <- RequirementFilter.parse_mcp_list(project, list_params(args)),
           {:ok, window} <- RequirementScheduleParams.list_window(args) do
        {:ok, %{requirements: summary_rows(project, filters, window)}}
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

  defp summary_rows(project, filters, window) do
    {filters, allocations} = schedule_filter(filters, window)
    requirements = Requirements.search_requirements(project, filters)

    %{data: rows} = RequirementJSON.index(%{requirements: requirements, allocations: allocations})

    Enum.map(rows, fn row ->
      reference = %Reference{type: "requirement", key: row.id}
      slug = if project == :all, do: row.project.slug, else: project.slug

      row
      |> Reply.as_json()
      |> Map.take(@summary_fields)
      |> Map.merge(%{"uri" => References.to_uri(reference), "project_slug" => slug})
    end)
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
  def requirement_show(%{"id" => id}, _ctx) do
    Reply.run(fn -> {:ok, detail(id)} end)
  end

  @doc false
  def requirement_create(args, ctx) do
    Reply.run(fn -> create(args, Caller.actor(ctx).id) end)
  end

  defp create(args, actor_id) do
    with {:ok, project} <- creation_project(args),
         {:ok, requirement} <- create_requirement(project, args, actor_id) do
      {:ok, detail(requirement.id)}
    end
  end

  defp create_requirement(project, args, actor_id) do
    attrs =
      args
      |> Map.take(["title", "description", "priority", "parent_id"])
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    Requirements.create_requirement(project, attrs, actor_id, :mcp)
  end

  @doc false
  def requirement_update(%{"id" => id} = args, _ctx) do
    attrs =
      args
      |> Map.take(["title", "description", "priority"])
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    if attrs == %{} do
      Reply.input_error(
        "nothing to update: pass title, description or priority to change a requirement"
      )
    else
      Reply.run(fn -> update(id, attrs) end)
    end
  end

  defp update(id, attrs) do
    requirement = Requirements.get_requirement!(id)

    with {:ok, requirement} <- Requirements.update_requirement(requirement, attrs) do
      {:ok, detail(requirement.id)}
    end
  end

  @doc false
  def bind_requirement_issue(
        %{"requirement_id" => requirement_id, "issue_id" => issue_id, "workspace_slug" => slug},
        _ctx
      ) do
    Reply.run(fn -> Requirements.bind_requirement_issue(requirement_id, issue_id, slug) end)
  end

  # The read behind `requirement show`: the requirement, and the documents
  # filed under it, as the controller renders both.
  defp detail(id) do
    requirement = Requirements.get_requirement!(id)
    documents = Utils.module(:documents).list_documents(%{requirement_id: requirement.id})

    %{"data" => requirement} =
      Reply.as_json(
        RequirementJSON.show(%{
          requirement: requirement,
          documents: documents,
          multica_issues: Requirements.list_multica_issues(requirement)
        })
      )

    requirement
  end

  defp scoped_project(%{"project_slug" => slug}),
    do: Utils.module(:projects).get_project_by_slug!(slug)

  defp scoped_project(_args), do: :all

  defp creation_project(args) do
    case args do
      %{"project_slug" => _, "parent_id" => _} ->
        Reply.input_error("supply project_slug or parent_id, not both")

      %{"project_slug" => slug} when is_binary(slug) and slug != "" ->
        {:ok, Utils.module(:projects).get_project_by_slug!(slug)}

      %{"parent_id" => parent} ->
        with {:ok, id} <- cast_uuid(parent, "parent_id") do
          {:ok, Requirements.get_requirement!(id).project}
        end

      _ ->
        Reply.input_error("supply project_slug or parent_id")
    end
  end

  defp cast_uuid(value, field) do
    case UUIDv7.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end
end
