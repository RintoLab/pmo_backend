defmodule RintoPMOWeb.MCP.RequirementTools do
  @moduledoc """
  Reading and refining requirements.

  These call `RintoPMO.Requirements` and its estimation and prioritization
  modules, the same code the requirement controller calls. The hierarchy -- a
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
  alias RintoPMO.Requirements.Estimation
  alias RintoPMO.Requirements.Prioritization
  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.RequirementFilter
  alias RintoPMOWeb.V1.RequirementJSON

  @statuses ~w(draft analyzed active completed)

  @summary_fields ~w(id project_id parent_id title status priority child_count updated_at)

  @doc false
  def register(server, toolset), do: Tool.register(server, tools(), toolset)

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
      Tool.new("requirement_estimate", &__MODULE__.requirement_estimate/2,
        title: "Estimate requirements",
        description:
          "Queues a model to fill in missing task estimates and difficulty ratings under " <>
            "the given open leaf requirements, descendants included. Answers with one " <>
            "entry per requirement: a job id, or the reason nothing was queued. Call " <>
            "`job_show` with that job id (optionally with `wait_seconds`) until its status " <>
            "is not running; on failure read `error`, and do not retry automatically.",
        input_schema:
          Schema.object(
            %{
              "requirement_ids" =>
                Schema.array("Requirement ids", Schema.uuid("A requirement id"),
                  min_items: 1,
                  max_items: 100
                )
            },
            ["requirement_ids"]
          )
      ),
      Tool.new("requirement_prioritize", &__MODULE__.requirement_prioritize/2,
        title: "Prioritize a requirement",
        description:
          "Queues a model to set one requirement's priority directly. A manual edit made " <>
            "while the job is queued wins, and the job then stops. Call `job_show` with the " <>
            "returned job id (optionally with `wait_seconds`) until its status is not " <>
            "running; on failure read `error`, and do not retry automatically.",
        input_schema: Schema.object(%{"id" => Schema.uuid("The requirement's id")}, ["id"])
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
  def requirement_estimate(%{"requirement_ids" => ids}, _ctx) do
    Reply.run(fn ->
      with {:ok, entries} <- Estimation.request(ids) do
        {:ok, %{estimates: entries}}
      end
    end)
  end

  @doc false
  def requirement_prioritize(%{"id" => id}, _ctx) do
    Reply.run(fn ->
      with {:ok, job} <- Prioritization.request(id) do
        {:ok, %{job: job}}
      end
    end)
  end

  # The read behind `requirement show`: the requirement, and the documents
  # filed under it, as the controller renders both.
  defp detail(id) do
    requirement = Requirements.get_requirement!(id)
    documents = Utils.module(:documents).list_documents(%{requirement_id: requirement.id})

    %{"data" => requirement} =
      Reply.as_json(RequirementJSON.show(%{requirement: requirement, documents: documents}))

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
