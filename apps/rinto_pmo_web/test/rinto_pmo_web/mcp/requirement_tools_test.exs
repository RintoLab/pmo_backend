defmodule RintoPMOWeb.MCP.RequirementToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.DocumentsMock
  alias RintoPMO.ProjectsMock
  alias RintoPMOWeb.MCP.Servers.All

  @server All

  describe "requirement_list" do
    test "lists one project's roots and says which project they belong to" do
      project = insert(:project, slug: "pmo")
      requirement = insert(:requirement, project: project, title: "Export")

      expect(ProjectsMock, :get_project_by_slug!, fn slug ->
        assert slug == "pmo"
        project
      end)

      assert {:ok, %{requirements: [row]}} =
               call(@server, "requirement_list", %{
                 "project_slug" => "pmo",
                 "parent_id" => "none"
               })

      assert row["id"] == requirement.id
      assert row["title"] == "Export"
      assert row["project_slug"] == "pmo"
      assert row["child_count"] == 0
    end

    test "lists across projects and takes the project from each row" do
      requirement = insert(:requirement, title: "Export")

      assert {:ok, %{requirements: rows}} =
               call(@server, "requirement_list", %{"parent_id" => "all"})

      row = Enum.find(rows, &(&1["id"] == requirement.id))
      assert row["project_slug"] == requirement.project.slug
    end

    test "an id that is not one is refused like the REST API refuses it" do
      assert refusal!(call(@server, "requirement_list", %{"parent_id" => "nope"})) ==
               "server returned 400 (bad_request): The request is invalid.\n  parent_id: is invalid"
    end
  end

  describe "requirement_show" do
    test "shows the requirement with its documents" do
      requirement = insert(:requirement, title: "Export")

      expect(DocumentsMock, :list_documents, fn filter ->
        assert filter == %{requirement_id: requirement.id}
        []
      end)

      assert {:ok, shown} = call(@server, "requirement_show", %{"id" => requirement.id})

      assert shown["id"] == requirement.id
      assert shown["title"] == "Export"
      assert shown["project"]["slug"] == requirement.project.slug
      assert shown["documents"] == []
      assert shown["child_count"] == 0
    end
  end

  describe "requirement_create" do
    test "creates a root requirement in a project" do
      project = insert(:project, slug: "pmo")

      expect(ProjectsMock, :get_project_by_slug!, fn "pmo" -> project end)
      expect(DocumentsMock, :list_documents, fn _filter -> [] end)

      assert {:ok, shown} =
               call(@server, "requirement_create", %{
                 "project_slug" => "pmo",
                 "title" => "Export",
                 "priority" => 2,
                 "description" => "Ship the export."
               })

      assert shown["title"] == "Export"
      assert shown["priority"] == 2
      assert shown["status"] == "waiting_analysis"
      assert shown["status_sequence"] == 1
      assert shown["project_id"] == project.id
    end

    test "needs exactly one of project and parent" do
      assert refusal!(call(@server, "requirement_create", %{"title" => "Export"})) =~
               "supply project_slug or parent_id"
    end
  end

  describe "requirement_update" do
    test "changes the fields it was given and leaves the rest" do
      requirement = insert(:requirement, title: "Old", priority: 3)

      expect(DocumentsMock, :list_documents, fn _filter -> [] end)

      assert {:ok, shown} =
               call(@server, "requirement_update", %{
                 "id" => requirement.id,
                 "title" => "New"
               })

      assert shown["title"] == "New"
      assert shown["priority"] == 3
      assert shown["status"] == "waiting_analysis"
      assert shown["scope_revision"] == 2

      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(@server, "requirement_update", %{
                 "id" => requirement.id,
                 "status" => "analyzing"
               })
    end

    test "needs something to change" do
      assert refusal!(call(@server, "requirement_update", %{"id" => UUIDv7.generate()})) =~
               "nothing to update"
    end
  end
end
