defmodule RintoPMOWeb.V1.ProjectJSON do
  alias RintoPMO.Projects.Project

  def index(%{projects: projects}) do
    %{data: Enum.map(projects, &summary/1)}
  end

  def show(%{project: project}) do
    %{data: summary(project)}
  end

  defp summary(%Project{} = project) do
    %{
      id: project.id,
      name: project.name,
      slug: project.slug,
      description: project.description,
      status: project.status,
      inserted_at: project.inserted_at,
      updated_at: project.updated_at
    }
  end
end
