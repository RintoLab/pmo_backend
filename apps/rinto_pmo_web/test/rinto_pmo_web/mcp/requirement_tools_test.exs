defmodule RintoPMOWeb.MCP.RequirementToolsTest do
  use RintoPMOWeb.MCPHelpers, async: false

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.DocumentsMock
  alias RintoPMO.MCPCredentials
  alias RintoPMO.Projects
  alias RintoPMO.ProjectsMock
  alias RintoPMO.Requirements
  alias RintoPMO.Requirements.Lifecycle
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  @server All

  describe "requirement-list" do
    test "lists one project's roots and says which project they belong to" do
      project = insert(:project, slug: "pmo")
      requirement = insert(:requirement, project: project, title: "Export")

      expect(ProjectsMock, :get_project_by_slug!, fn slug ->
        assert slug == "pmo"
        project
      end)

      assert {:ok, %{requirements: [row]}} =
               call(@server, "requirement-list", %{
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
               call(@server, "requirement-list", %{"parent_id" => "all"})

      row = Enum.find(rows, &(&1["id"] == requirement.id))
      assert row["project_slug"] == requirement.project.slug
    end

    test "an id that is not one is refused like the REST API refuses it" do
      assert refusal!(call(@server, "requirement-list", %{"parent_id" => "nope"})) ==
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
      assert shown["multica_issues"] == []
      assert shown["child_count"] == 0
    end
  end

  describe "bind_requirement_issue" do
    test "reads the same multi-workspace links across details and uses the current web origin" do
      previous = Application.fetch_env(:rinto_pmo_web, :multica_web_origin)

      on_exit(fn ->
        case previous do
          {:ok, origin} -> Application.put_env(:rinto_pmo_web, :multica_web_origin, origin)
          :error -> Application.delete_env(:rinto_pmo_web, :multica_web_origin)
        end
      end)

      a = insert(:requirement)
      child = insert(:requirement, project: a.project, parent_id: a.id)
      b = insert(:requirement)
      x = Ecto.UUID.generate()
      y = Ecto.UUID.generate()

      for {requirement, issue_id, slug} <- [
            {a, x, "first-workspace"},
            {a, x, "first-workspace"},
            {a, x, "do-not-overwrite"},
            {a, y, "second-workspace"},
            {b, x, "first-workspace"}
          ] do
        args = bind_args(String.upcase(requirement.id), String.upcase(issue_id), slug)

        assert call(@server, "bind_requirement_issue", args) ==
                 {:ok, %{requirement_id: requirement.id, issue_id: issue_id}}
      end

      for origin <- [nil, "https://multica-old.test", "https://multica-new.test"] do
        Application.put_env(:rinto_pmo_web, :multica_web_origin, origin)
        first = issue_ref(origin, "first-workspace", x)
        second = issue_ref(origin, "second-workspace", y)

        assert_details(a, Enum.sort_by([first, second], & &1["issue_id"]))
        assert_details(child, [])
        assert_details(b, [first])
      end

      assert %{"data" => rows} =
               build_conn()
               |> authenticate()
               |> get(~p"/api/v1/requirements")
               |> json_response(200)

      assert Enum.any?(rows, &(&1["id"] == a.id))
      refute Enum.any?(rows, &Map.has_key?(&1, "multica_issues"))
    end

    test "rejects missing params, invalid IDs or slugs, and absent requirements without writing" do
      requirement = insert(:requirement)
      args = bind_args(requirement.id, Ecto.UUID.generate())

      for field <- Map.keys(args) do
        assert {:error, %FastestMCP.Error{code: :invalid_params}} =
                 call(@server, "bind_requirement_issue", Map.delete(args, field))
      end

      for field <- ["requirement_id", "issue_id"] do
        assert refusal!(call(@server, "bind_requirement_issue", %{args | field => "RINTO-129"})) =~
                 "400 (bad_request): The request is invalid.\n  #{field}: is invalid"
      end

      for invalid <- ["", "https://example.test", "example.test", "a/b", "..", "a%2Fb", "a\n"] do
        assert refusal!(
                 call(@server, "bind_requirement_issue", %{args | "workspace_slug" => invalid})
               ) =~ "400 (bad_request): The request is invalid.\n  workspace_slug: is invalid"
      end

      assert refusal!(
               call(@server, "bind_requirement_issue", %{
                 args
                 | "requirement_id" => UUIDv7.generate()
               })
             ) =~ "404 (not_found)"

      assert Requirements.list_multica_issues(requirement) == []
    end

    test "a credential without the new capability cannot register a binding", ctx do
      requirement = insert(:requirement)
      issue_id = Ecto.UUID.generate()

      assert {:ok, _, token} =
               MCPCredentials.issue(ctx.human_actor, ctx.current_actor.id, [
                 "tool:requirement_show"
               ])

      assert {:error, %FastestMCP.Error{code: :filtered}} =
               call(
                 @server,
                 "bind_requirement_issue",
                 bind_args(requirement.id, issue_id),
                 %{"authorization" => "Bearer #{token}"}
               )

      assert Requirements.list_multica_issues(requirement) == []
    end

    test "rejects new bindings after requirement or project archive but permits retries", ctx do
      for archive <- [:requirement, :project] do
        project = insert(:project)
        {:ok, requirement} = Requirements.create_requirement(project, %{title: "Binding history"})
        issue_id = Ecto.UUID.generate()
        args = bind_args(requirement.id, issue_id)
        assert {:ok, binding} = call(@server, "bind_requirement_issue", args)

        case archive do
          :requirement ->
            assert {:ok, _} =
                     Lifecycle.transition(requirement.id, ctx.human_actor, :rest, %{
                       "command_id" => Ecto.UUID.generate(),
                       "expected_sequence" => 1,
                       "to_status" => "cancelled"
                     })

            assert {:ok, _} = Requirements.archive_requirement(requirement)

          :project ->
            assert {:ok, _} = Projects.archive_project(project)
        end

        assert {:ok, ^binding} =
                 call(@server, "bind_requirement_issue", %{args | "workspace_slug" => "not-a-key"})

        assert [%{issue_id: ^issue_id, workspace_slug: "test-workspace"}] =
                 Requirements.list_multica_issues(requirement)

        assert refusal!(
                 call(@server, "bind_requirement_issue", %{
                   args
                   | "issue_id" => Ecto.UUID.generate()
                 })
               ) =~ "422 (validation_error)"

        expect(DocumentsMock, :list_documents, fn _ -> [] end)

        assert {:ok, %{"multica_issues" => [%{"issue_id" => ^issue_id, "url" => nil}]}} =
                 call(@server, "requirement_show", %{"id" => requirement.id})
      end
    end
  end

  defp bind_args(requirement_id, issue_id, slug \\ "test-workspace") do
    %{"requirement_id" => requirement_id, "issue_id" => issue_id, "workspace_slug" => slug}
  end

  defp issue_ref(origin, slug, id) do
    %{"issue_id" => id, "url" => if(origin, do: "#{origin}/#{slug}/issues/#{id}")}
  end

  defp assert_details(requirement, expected) do
    expect(DocumentsMock, :list_documents, fn args ->
      assert args == %{requirement_id: requirement.id}
      []
    end)

    assert {:ok, %{"multica_issues" => ^expected}} =
             call(@server, "requirement_show", %{"id" => requirement.id})

    for path <- [
          ~p"/api/v1/requirements/#{requirement.id}",
          ~p"/api/v1/projects/#{requirement.project.slug}/requirements/#{requirement.id}"
        ] do
      assert %{"data" => %{"multica_issues" => ^expected}} =
               build_conn() |> authenticate() |> get(path) |> json_response(200)
    end
  end

  describe "requirement-create" do
    test "creates a root requirement in a project" do
      project = insert(:project, slug: "pmo")

      expect(ProjectsMock, :get_project_by_slug!, fn "pmo" -> project end)
      expect(DocumentsMock, :list_documents, fn _filter -> [] end)

      assert {:ok, shown} =
               call(@server, "requirement-create", %{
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
      assert refusal!(call(@server, "requirement-create", %{"title" => "Export"})) =~
               "supply project_slug or parent_id"

      assert refusal!(
               call(@server, "requirement-create", %{
                 "title" => "Export",
                 "project_slug" => "pmo",
                 "parent_id" => ""
               })
             ) =~ "not both"
    end
  end

  describe "requirement-update" do
    test "changes the fields it was given and leaves the rest" do
      requirement = insert(:requirement, title: "Old", priority: 3)

      expect(DocumentsMock, :list_documents, fn _filter -> [] end)

      assert {:ok, shown} =
               call(@server, "requirement-update", %{
                 "id" => requirement.id,
                 "title" => "New"
               })

      assert shown["title"] == "New"
      assert shown["priority"] == 3
      assert shown["status"] == "waiting_analysis"
      assert shown["status_sequence"] == 1

      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(@server, "requirement-update", %{
                 "id" => requirement.id,
                 "title" => "Must not be written",
                 "status" => "analyzing"
               })

      assert %{title: "New", status: :waiting_analysis, status_sequence: 1} =
               Requirements.get_requirement!(requirement.id)
    end

    test "needs something to change" do
      assert refusal!(call(@server, "requirement-update", %{"id" => UUIDv7.generate()})) =~
               "nothing to update"
    end
  end
end
