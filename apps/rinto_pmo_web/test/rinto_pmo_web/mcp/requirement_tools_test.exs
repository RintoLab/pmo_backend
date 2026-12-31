defmodule RintoPMOWeb.MCP.RequirementToolsTest do
  use RintoPMOWeb.MCPHelpers, async: false

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.Requirements
  alias RintoPMO.Requirements.Lifecycle
  alias RintoPMOWeb.MCP.FixtureServer, as: All
  alias RintoPMOWeb.MCPHelpers

  @server All
  @bind_tool "requirement-bind_multica_issue"

  describe "requirement-list" do
    test "lists roots" do
      requirement = insert(:requirement, title: "Export")

      assert {:ok, %{requirements: [row]}} =
               call(@server, "requirement-list", %{
                 "parent_id" => "none"
               })

      assert row["id"] == requirement.id
      assert row["title"] == "Export"
      assert row["child_count"] == 0
      refute Map.has_key?(row, "project_id")
      refute Map.has_key?(row, "project_slug")
    end

    test "an id that is not one is refused like the REST API refuses it" do
      assert refusal!(call(@server, "requirement-list", %{"parent_id" => "nope"})) ==
               "server returned 400 (bad_request): The request is invalid.\n  parent_id: is invalid"
    end
  end

  describe "REST requirement detail" do
    test "shows the requirement with its documents" do
      requirement = insert(:requirement, title: "Export")

      assert %{"data" => shown} =
               authenticate(build_conn())
               |> get(~p"/api/v1/requirements/#{requirement.id}")
               |> json_response(200)

      assert shown["id"] == requirement.id
      assert shown["title"] == "Export"
      assert shown["documents"] == []
      assert shown["multica_issues"] == []
      assert shown["child_count"] == 0
    end
  end

  describe @bind_tool do
    test "reads the same multi-workspace links across details and uses the current web origin" do
      previous = Application.fetch_env(:rinto_pmo_web, :multica_web_origin)

      on_exit(fn ->
        case previous do
          {:ok, origin} -> Application.put_env(:rinto_pmo_web, :multica_web_origin, origin)
          :error -> Application.delete_env(:rinto_pmo_web, :multica_web_origin)
        end
      end)

      a = insert(:requirement)
      child = insert(:requirement, parent_id: a.id)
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

        assert call(@server, @bind_tool, args) ==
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
                 call(@server, @bind_tool, Map.delete(args, field))
      end

      for field <- ["requirement_id", "issue_id"] do
        assert refusal!(call(@server, @bind_tool, %{args | field => "RINTO-129"})) =~
                 "400 (bad_request): The request is invalid.\n  #{field}: is invalid"
      end

      for invalid <- ["", "https://example.test", "example.test", "a/b", "..", "a%2Fb", "a\n"] do
        assert refusal!(call(@server, @bind_tool, %{args | "workspace_slug" => invalid})) =~
                 "400 (bad_request): The request is invalid.\n  workspace_slug: is invalid"
      end

      assert refusal!(
               call(@server, @bind_tool, %{
                 args
                 | "requirement_id" => UUIDv7.generate()
               })
             ) =~ "404 (not_found)"

      assert Requirements.list_multica_issues(requirement) == []
    end

    test "a credential without the binding grant cannot register a binding", ctx do
      requirement = insert(:requirement)
      issue_id = Ecto.UUID.generate()

      assert {:ok, _, token} =
               MCPHelpers.issue(ctx.human_actor, ctx.current_actor.id, [
                 "tool:requirement_show"
               ])

      assert {:error, %FastestMCP.Error{code: :filtered}} =
               call(
                 @server,
                 @bind_tool,
                 bind_args(requirement.id, issue_id),
                 %{"authorization" => "Bearer #{token}"}
               )

      assert Requirements.list_multica_issues(requirement) == []
    end

    test "rejects new bindings after requirement archival but permits retries", ctx do
      {:ok, requirement} =
        RintoPMO.Factory.create_requirement_fixture(%{title: "Binding history"})

      issue_id = Ecto.UUID.generate()
      args = bind_args(requirement.id, issue_id)
      assert {:ok, binding} = call(@server, @bind_tool, args)

      assert {:ok, _} =
               Lifecycle.transition(requirement.id, ctx.human_actor, :rest, %{
                 "command_id" => Ecto.UUID.generate(),
                 "expected_sequence" => 1,
                 "to_status" => "cancelled"
               })

      assert {:ok, _} = Requirements.archive_requirement(requirement)

      assert {:ok, ^binding} =
               call(@server, @bind_tool, %{args | "workspace_slug" => "not-a-key"})

      assert [%{issue_id: ^issue_id, workspace_slug: "test-workspace"}] =
               Requirements.list_multica_issues(requirement)

      assert refusal!(
               call(@server, @bind_tool, %{
                 args
                 | "issue_id" => Ecto.UUID.generate()
               })
             ) =~ "422 (validation_error)"

      assert {:ok, %{contents: [%{content: body}]}} =
               FastestMCP.read_resource(@server, "rinto://requirement/#{requirement.id}",
                 auth_input: caller()
               )

      assert %{"multica_issues" => [%{"issue_id" => ^issue_id, "url" => nil}]} =
               JSON.decode!(body)
    end
  end

  defp bind_args(requirement_id, issue_id, slug \\ "test-workspace") do
    %{"requirement_id" => requirement_id, "issue_id" => issue_id, "workspace_slug" => slug}
  end

  defp issue_ref(origin, slug, id) do
    %{"issue_id" => id, "url" => if(origin, do: "#{origin}/#{slug}/issues/#{id}")}
  end

  defp assert_details(requirement, expected) do
    assert {:ok, %{contents: [%{content: body}]}} =
             FastestMCP.read_resource(@server, "rinto://requirement/#{requirement.id}",
               auth_input: caller()
             )

    assert %{"multica_issues" => ^expected} = detail = JSON.decode!(body)
    refute Map.has_key?(detail, "project_id")

    assert %{"data" => %{"multica_issues" => ^expected}} =
             build_conn()
             |> authenticate()
             |> get(~p"/api/v1/requirements/#{requirement.id}")
             |> json_response(200)
  end

  describe "requirement-create" do
    test "creates a root requirement" do
      assert {:ok, shown} =
               call(@server, "requirement-create", %{
                 "title" => "Export",
                 "priority" => 2,
                 "description" => "Ship the export."
               })

      assert %{
               "id" => id,
               "body_revision_id" => revision,
               "parent_id" => nil,
               "result" => "created"
             } = shown

      assert Enum.sort(Map.keys(shown)) ==
               ~w(body_revision_id content_document_id id parent_id result)

      assert is_binary(revision)

      assert %{title: "Export", priority: 2, status: :backlog, status_sequence: 1} =
               Requirements.get_requirement!(id)
    end
  end

  describe "requirement-update" do
    test "changes the fields it was given and leaves the rest" do
      requirement = insert(:requirement, title: "Old", priority: 3)
      base_rev = Requirements.get_requirement!(requirement.id).body_revision_id

      assert {:ok, shown} =
               call(@server, "requirement-update", %{
                 "id" => requirement.id,
                 "title" => "New",
                 "base_body_revision_id" => base_rev
               })

      assert %{"id" => id, "result" => "updated", "body_revision_id" => next_rev} = shown
      assert id == requirement.id and is_binary(next_rev) and next_rev != base_rev

      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call(@server, "requirement-update", %{
                 "id" => requirement.id,
                 "title" => "Must not be written",
                 "status" => "in_design"
               })

      assert %{title: "New", status: :backlog, status_sequence: 1} =
               Requirements.get_requirement!(requirement.id)
    end

    test "needs something to change" do
      assert refusal!(call(@server, "requirement-update", %{"id" => UUIDv7.generate()})) =~
               "nothing to update"
    end
  end
end
