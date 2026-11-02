defmodule RintoPMOWeb.MCP.TaskToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.DocumentsMock
  alias RintoPMO.ProjectsMock
  alias RintoPMO.TasksMock
  alias RintoPMOWeb.MCP.Toolsets

  @server Toolsets.server(:all)

  describe "task_list" do
    test "reads typed arguments through the REST filter parser" do
      task = insert(:task)

      expect(TasksMock, :list_tasks, fn filter ->
        assert filter == %{
                 assignee_id: nil,
                 live: true,
                 priority: 1,
                 scheduled: false,
                 sort: :plan
               }

        [task]
      end)

      assert {:ok, %{tasks: [row]}} =
               call(@server, "task_list", %{
                 "assignee_id" => "none",
                 "live" => true,
                 "priority" => 1,
                 "scheduled" => false,
                 "sort" => "plan"
               })

      assert row.id == task.id
      assert row.title == task.title
      refute Map.has_key?(row, :description)
    end

    test "mine is the token's actor, not an id the caller supplies", %{current_actor: actor} do
      task = insert(:task, assignee_id: actor.id)

      expect(TasksMock, :list_tasks, fn filter ->
        assert filter == %{assignee_id: actor.id}
        [task]
      end)

      assert {:ok, %{tasks: [row]}} = call(@server, "task_list", %{"mine" => true})
      assert row.assignee_id == actor.id
    end

    test "refuses mine together with an assignee" do
      assert refusal!(call(@server, "task_list", %{"mine" => true, "assignee_id" => "none"})) =~
               "pass mine or assignee_id, not both"
    end

    test "scopes to a project by slug" do
      project = insert(:project)

      expect(ProjectsMock, :get_active_project_by_slug!, fn slug ->
        assert slug == project.slug
        project
      end)

      expect(TasksMock, :list_tasks, fn ^project, %{} -> [] end)

      assert {:ok, %{tasks: []}} = call(@server, "task_list", %{"project_slug" => project.slug})
    end

    test "an id that is not one is refused as REST refuses it" do
      assert refusal!(call(@server, "task_list", %{"repo_id" => "nope"})) ==
               "server returned 400 (bad_request): The request is invalid.\n  repo_id: is invalid"
    end
  end

  describe "task_show" do
    test "shows every field" do
      task = insert(:task, description: "Do it")

      expect(TasksMock, :get_task!, fn id ->
        assert id == task.id
        task
      end)

      assert {:ok, shown} = call(@server, "task_show", %{"task_id" => task.id})
      assert shown.id == task.id
      assert shown.description == "Do it"
    end

    test "a task that is not there is a 404" do
      expect(TasksMock, :get_task!, fn _id ->
        raise Ecto.NoResultsError, queryable: RintoPMO.Tasks.Task
      end)

      assert refusal!(call(@server, "task_show", %{"task_id" => UUIDv7.generate()})) =~
               ~r/^server returned 404 \(not_found\): /
    end
  end

  describe "task_stats" do
    test "renders the project's counts as the REST view does" do
      project = insert(:project)
      actor_id = insert(:actor).id

      expect(ProjectsMock, :get_active_project_by_slug!, fn _slug -> project end)

      expect(TasksMock, :project_stats, fn ^project ->
        %{
          total: 3,
          unassigned: 1,
          overdue: 0,
          by_status: %{open: 2, done: 1},
          by_assignee: [%{actor_id: actor_id, counts: %{open: 2}}],
          estimate: %{
            total: nil,
            remaining: nil,
            unestimated_tasks: 3,
            unestimated_tasks_remaining: 2
          },
          actual: %{total: nil, unmeasured_tasks: 3}
        }
      end)

      assert {:ok, stats} = call(@server, "task_stats", %{"project_slug" => project.slug})
      assert stats["total"] == 3
      assert stats["by_status"] == %{"open" => 2, "done" => 1}
      assert [%{"actor_id" => ^actor_id}] = stats["by_assignee"]
    end
  end

  describe "task_create" do
    test "creates the task in the project it names" do
      project = insert(:project)
      requirement = insert(:requirement, project: project)
      repo = insert(:project_repo, project: project)
      task = insert(:task, project: project, requirement: requirement, repo: repo)

      expect(ProjectsMock, :get_active_project_by_slug!, fn _slug -> project end)

      expect(TasksMock, :create_task, fn ^project, attrs ->
        assert attrs == %{
                 "title" => "Wire the estimator",
                 "requirement_id" => requirement.id,
                 "repo_id" => repo.id,
                 "difficulty" => 5
               }

        {:ok, task}
      end)

      assert {:ok, created} =
               call(@server, "task_create", %{
                 "project_slug" => project.slug,
                 "title" => "Wire the estimator",
                 "requirement_id" => requirement.id,
                 "repo_id" => repo.id,
                 "difficulty" => 5
               })

      assert created.id == task.id
    end
  end

  describe "task_update" do
    test "changes only the fields it was given" do
      task = insert(:task)

      expect(TasksMock, :get_task!, fn _id -> task end)

      expect(TasksMock, :update_task, fn ^task, attrs ->
        assert attrs == %{"title" => "Tighter", "difficulty" => nil}
        {:ok, %{task | title: "Tighter"}}
      end)

      assert {:ok, updated} =
               call(@server, "task_update", %{
                 "task_id" => task.id,
                 "title" => "Tighter",
                 "difficulty" => nil
               })

      assert updated.title == "Tighter"
    end
  end

  describe "task_sync" do
    test "applies the document's items and returns what happened" do
      document = insert(:document)
      repo_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(TasksMock, :sync_document, fn ^document, attrs ->
        assert attrs == %{
                 "base_revision_id" => "01990000-0000-7000-8000-000000000031",
                 "tasks" => [%{"key" => "T001", "title" => "One", "repo_id" => repo_id}]
               }

        {:ok, %{document_id: document.id, revision_id: UUIDv7.generate(), items: []}}
      end)

      task = %{"key" => "T001", "title" => "One", "repo_id" => repo_id}

      assert {:ok, sync} =
               call(@server, "task_sync", %{
                 "document_id" => document.id,
                 "base_revision_id" => "01990000-0000-7000-8000-000000000031",
                 "tasks" => [task]
               })

      assert sync["document_id"] == document.id
      assert sync["items"] == []
    end
  end

  describe "moving a task" do
    test "assigns to an actor" do
      task = insert(:task)
      actor_id = insert(:actor).id

      expect(TasksMock, :get_task!, fn _id -> task end)

      expect(TasksMock, :assign_task, fn ^task, ^actor_id ->
        {:ok, %{task | assignee_id: actor_id}}
      end)

      assert {:ok, %{assignee_id: ^actor_id}} =
               call(@server, "task_assign", %{"task_id" => task.id, "actor_id" => actor_id})
    end

    test "claims as the token's actor, whatever the arguments say", %{current_actor: actor} do
      task = insert(:task)
      actor_id = actor.id

      expect(TasksMock, :get_task!, fn id ->
        assert id == task.id
        task
      end)

      expect(TasksMock, :claim_task, fn ^task, ^actor_id ->
        {:ok, %{task | assignee_id: actor_id}}
      end)

      assert {:ok, %{assignee_id: ^actor_id}} =
               call(@server, "task_claim", %{"task_id" => task.id})
    end

    test "losing a claim race reads as the server's refusal" do
      task = insert(:task)
      winner_id = insert(:actor).id

      expect(TasksMock, :get_task!, fn _id -> task end)

      expect(TasksMock, :claim_task, fn ^task, _actor_id ->
        {:error, :task_already_claimed, %{assignee_id: winner_id, status: :open}}
      end)

      message = refusal!(call(@server, "task_claim", %{"task_id" => task.id}))

      assert message =~ ~r/^server returned 409 \(task_already_claimed\): /
      assert message =~ "  assignee_id: #{winner_id}"
      assert message =~ "  status: open"
    end

    test "releases as the token's actor" do
      task = insert(:task, assignee_id: nil)

      expect(TasksMock, :get_task!, fn _id -> task end)
      expect(TasksMock, :release_task, fn ^task, _actor_id -> {:ok, task} end)

      assert {:ok, %{id: id}} = call(@server, "task_release", %{"task_id" => task.id})
      assert id == task.id
    end

    test "starts, completes, cancels and reopens through the context" do
      task = insert(:task)

      for {tool, event} <- [
            {"task_start", :start},
            {"task_cancel", :cancel},
            {"task_reopen", :reopen},
            {"task_complete", :complete}
          ] do
        expect(TasksMock, :get_task!, fn _id -> task end)

        expect(TasksMock, :transition_task, fn ^task, ^event, _actor_id, _attrs ->
          {:ok, task}
        end)

        assert {:ok, %{id: id}} = call(@server, tool, %{"task_id" => task.id})
        assert id == task.id
      end
    end

    test "completes with the minutes the caller reports", %{current_actor: actor} do
      task = insert(:task)
      actor_id = actor.id

      expect(TasksMock, :get_task!, fn _id -> task end)

      expect(TasksMock, :transition_task, fn ^task, :complete, ^actor_id, attrs ->
        assert attrs == %{"actual_minutes" => 90}
        {:ok, %{task | status: :done}}
      end)

      assert {:ok, %{status: :done}} =
               call(@server, "task_complete", %{"task_id" => task.id, "actual_minutes" => 90})
    end

    test "deletes only a row that should never have existed" do
      task = insert(:task)

      expect(TasksMock, :get_task!, fn _id -> task end)
      expect(TasksMock, :delete_task, fn ^task -> {:ok, task} end)

      assert {:ok, message} = call(@server, "task_delete", %{"task_id" => task.id})
      assert message == "deleted task #{task.id}"
    end
  end
end
