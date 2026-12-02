defmodule RintoPMO.ProjectsTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Projects
  alias RintoPMO.Projects.Project

  describe "projects" do
    test "creates a project and fetches details by slug" do
      assert {:ok, %Project{} = project} =
               Projects.create_project(%{
                 name: "Rinto PMO",
                 slug: "rinto-pmo",
                 description: "Project management"
               })

      fetched = Projects.get_project_by_slug!(project.slug)

      assert fetched.id == project.id
    end

    test "lists and fetches only active projects through the active lookup" do
      active = insert(:project, name: "Active")
      archived = insert(:project, name: "Archived", status: :archived)

      assert Enum.map(Projects.list_projects(), & &1.id) == [active.id]
      assert Projects.get_active_project_by_slug!(active.slug).id == active.id
      assert Projects.get_project_by_slug!(archived.slug).id == archived.id

      assert_raise Ecto.NoResultsError, fn ->
        Projects.get_active_project_by_slug!(archived.slug)
      end
    end

    test "enforces unique project slugs" do
      insert(:project, slug: "same-slug")

      assert {:error, changeset} =
               Projects.create_project(%{
                 name: "Duplicate",
                 slug: "same-slug",
                 description: "Duplicate"
               })

      assert "has already been taken" in errors_on(changeset).slug
    end

    test "ordinary updates cannot change status" do
      project = insert(:project, status: :active)

      assert {:ok, updated} =
               Projects.update_project(project, %{name: "Updated", status: :archived})

      assert updated.name == "Updated"
      assert updated.status == :active
    end

    test "updates refuse to rename the project slug" do
      project = insert(:project, slug: "old-slug")

      assert {:error, changeset} = Projects.update_project(project, %{slug: "new-slug"})
      assert [_message] = errors_on(changeset).slug
      assert Projects.get_project_by_slug!("old-slug").id == project.id
    end

    test "updates accept the slug the project already has" do
      project = insert(:project, slug: "same-slug")

      assert {:ok, updated} =
               Projects.update_project(project, %{name: "Updated", slug: "same-slug"})

      assert updated.name == "Updated"
      assert updated.slug == "same-slug"
    end

    test "archives a project idempotently without deleting it" do
      project = insert(:project)

      assert {:ok, archived} = Projects.archive_project(project)
      assert archived.status == :archived
      assert {:ok, archived_again} = Projects.archive_project(archived)
      assert archived_again.status == :archived
      assert Projects.get_project_by_slug!(project.slug).id == project.id
      assert Projects.list_projects() == []
    end
  end
end
