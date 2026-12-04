defmodule RintoPMOWeb.MCP.RequirementTools do
  @moduledoc """
  Reading and refining requirements.

  These tools use the same requirements context as REST. The hierarchy -- a
  root requirement per project, children under it, and the leaf that owns
  tasks -- is the context's, not this layer's: a tool only names the scope it
  was given and renders what came back.

  Unlike the task and document tools, the requirements context has no injector
  to swap in a mock: these tests are DB-backed instead. The list's ordering and
  parent scope still come from the controller's own parser
  (`RintoPMOWeb.V1.RequirementFilter`), so the two channels cannot disagree
  about what a parameter means.
  """

  alias RintoPMO.Requirements
  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.RequirementFilter
  alias RintoPMOWeb.V1.RequirementJSON

  @statuses ~w(draft analyzed active completed)

  @summary_fields ~w(id project_id parent_id title status priority child_count updated_at)

  @doc false
  def register(server), do: Tool.register(server, tools())

  @doc false
  def tools do
    [
      Tool.new("requirement_list", &__MODULE__.requirement_list/2,
        title: "List requirements",
        description:
          "Lists unarchived requirements. Without `project_slug`, every project's roots; " <>
            "with it, that project's. `parent_id` selects direct children, `none` the " <>
            "roots, and `all` every level. Each row names the project it belongs to.",
        input_schema:
          Schema.object(%{
            "project_slug" => Schema.string("Only this project's requirements"),
            "parent_id" => Schema.string("A requirement id, or the words none and all"),
            "sort" => Schema.enum("Order of the rows", ~w(created updated priority))
          }),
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
      Tool.new("requirement_create", &__MODULE__.requirement_create/2,
        title: "Create a requirement",
        description:
          "Creates a draft requirement, as a project's root or under an open parent. " <>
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
      Tool.new("requirement_update", &__MODULE__.requirement_update/2,
        title: "Update a requirement",
        description:
          "Changes a requirement's title, description, priority or progress marker. " <>
            "Absent fields are left alone. The progress marker is reversible and never " <>
            "changes the work under it.",
        input_schema:
          Schema.object(
            %{
              "id" => Schema.uuid("The requirement's id"),
              "title" => Schema.string("Replacement title"),
              "description" => Schema.string("Replacement description as Markdown"),
              "priority" => Schema.integer("1 highest to 5", minimum: 1, maximum: 5),
              "status" => Schema.enum("The progress marker", @statuses)
            },
            ["id"]
          )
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

  @doc false
  def requirement_list(args, _ctx) do
    Reply.run(fn ->
      project = scoped_project(args)

      with {:ok, %{sort: sort, parent_id: parent_id}} <- RequirementFilter.parse(project, args) do
        requirements = Requirements.list_requirements(project, parent_id, sort)
        %{"data" => rows} = Reply.as_json(RequirementJSON.index(%{requirements: requirements}))

        {:ok,
         %{
           requirements:
             Enum.map(rows, fn row ->
               row
               |> Map.take(@summary_fields)
               |> Map.put(
                 "project_slug",
                 Map.get(args, "project_slug") || get_in(row, ["project", "slug"])
               )
             end)
         }}
      end
    end)
  end

  @doc false
  def requirement_show(%{"id" => id}, _ctx) do
    Reply.run(fn -> {:ok, detail(id)} end)
  end

  @doc false
  def requirement_create(args, _ctx) do
    Reply.run(fn -> create(args) end)
  end

  defp create(args) do
    with {:ok, project} <- creation_project(args),
         {:ok, requirement} <- create_requirement(project, args) do
      {:ok, detail(requirement.id)}
    end
  end

  defp create_requirement(project, args) do
    attrs =
      args
      |> Map.take(["title", "description", "priority", "parent_id"])
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    Requirements.create_requirement(project, attrs)
  end

  @doc false
  def requirement_update(%{"id" => id} = args, _ctx) do
    attrs =
      args
      |> Map.take(["title", "description", "priority", "status"])
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    if attrs == %{} do
      Reply.input_error(
        "nothing to update: pass title, description, priority or status to change a requirement"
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

  defp scoped_project(%{"project_slug" => slug}) when is_binary(slug) and slug != "",
    do: Utils.module(:projects).get_project_by_slug!(slug)

  defp scoped_project(_args), do: :all

  defp creation_project(args) do
    case {presence(Map.get(args, "project_slug")), presence(Map.get(args, "parent_id"))} do
      {slug, parent} when is_binary(slug) and is_binary(parent) ->
        Reply.input_error("supply project_slug or parent_id, not both")

      {slug, _parent} when is_binary(slug) ->
        {:ok, Utils.module(:projects).get_project_by_slug!(slug)}

      {_slug, parent} when is_binary(parent) ->
        with {:ok, id} <- cast_uuid(parent, "parent_id") do
          {:ok, Requirements.get_requirement!(id).project}
        end

      {nil, nil} ->
        Reply.input_error("supply project_slug or parent_id")
    end
  end

  defp presence(value) when is_binary(value) and value != "", do: value
  defp presence(_absent), do: nil

  defp cast_uuid(value, field) do
    case UUIDv7.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end
end
