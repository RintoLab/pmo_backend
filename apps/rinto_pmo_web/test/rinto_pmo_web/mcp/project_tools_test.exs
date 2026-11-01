defmodule RintoPMOWeb.MCP.ProjectToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.ProjectsMock
  alias RintoPMOWeb.MCP.Toolsets

  @server Toolsets.server(:all)

  describe "project_list" do
    test "lists projects with the fields the next call needs" do
      project = insert(:project, slug: "pmo", name: "Rinto PMO")

      expect(ProjectsMock, :list_projects, fn -> [project] end)

      assert {:ok, %{projects: [row]}} = call(@server, "project_list", %{})
      assert row["id"] == project.id
      assert row["slug"] == "pmo"
      assert row["name"] == "Rinto PMO"
      assert row["status"] == "active"
      refute Map.has_key?(row, "description")
    end
  end

  describe "project_show" do
    test "shows the repositories an agent needs to clone the code itself" do
      project = insert(:project, slug: "pmo", description: "Project management")
      repo = insert(:project_repo, project: project, name: "backend")

      project = RintoPMO.Repo.preload(project, :repos)

      expect(ProjectsMock, :get_project_by_slug!, fn slug ->
        assert slug == "pmo"
        project
      end)

      assert {:ok, shown} = call(@server, "project_show", %{"slug" => "pmo"})

      assert shown["slug"] == "pmo"
      assert shown["description"] == "Project management"
      assert [%{"id" => id, "name" => "backend", "git_url" => git_url}] = shown["repos"]
      assert id == repo.id
      assert git_url == repo.git_url
    end

    test "a slug that names no project is a 404" do
      expect(ProjectsMock, :get_project_by_slug!, fn _slug ->
        raise Ecto.NoResultsError, queryable: RintoPMO.Projects.Project
      end)

      assert refusal!(call(@server, "project_show", %{"slug" => "nothing"})) =~
               ~r/^server returned 404 \(not_found\): /
    end
  end
end
