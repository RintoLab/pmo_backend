defmodule RintoPMOWeb.MCP.ProjectTools do
  @moduledoc "Finding projects and reading their metadata."

  alias RintoPMO.Utils
  alias RintoPMOWeb.MCP.Reply
  alias RintoPMOWeb.MCP.Schema
  alias RintoPMOWeb.MCP.Tool
  alias RintoPMOWeb.V1.ProjectJSON

  @summary_fields ~w(id slug name status)

  @doc false
  def register(server, toolset), do: Tool.register(server, tools(), toolset)

  @doc false
  def tools do
    [
      Tool.new("project_list", &__MODULE__.project_list/2,
        title: "List projects",
        description:
          "Lists the active projects, with the slug every other call takes and the status " <>
            "that says whether work can be filed into one.",
        input_schema: Schema.object(%{}),
        annotations: Tool.read_only()
      ),
      Tool.new("project_show", &__MODULE__.project_show/2,
        title: "Show a project",
        description: "Shows one project’s metadata.",
        input_schema: Schema.object(%{"slug" => Schema.string("The project's slug")}, ["slug"]),
        annotations: Tool.read_only()
      )
    ]
  end

  @doc false
  def project_list(_args, _ctx) do
    Reply.run(fn ->
      projects = Utils.module(:projects).list_projects()
      %{"data" => rows} = Reply.as_json(ProjectJSON.index(%{projects: projects}))

      {:ok, %{projects: Enum.map(rows, &Map.take(&1, @summary_fields))}}
    end)
  end

  @doc false
  def project_show(%{"slug" => slug}, _ctx) do
    Reply.run(fn ->
      project = Utils.module(:projects).get_project_by_slug!(slug)
      %{"data" => project} = Reply.as_json(ProjectJSON.show(%{project: project}))

      {:ok, project}
    end)
  end
end
