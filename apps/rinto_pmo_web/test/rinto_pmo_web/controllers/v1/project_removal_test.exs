defmodule RintoPMOWeb.V1.ProjectRemovalTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.{Documents, DocumentsMock, Repo, Tasks, TasksMock}

  test "the migrated schema has no project ownership but keeps facts and Gitea cards" do
    assert %{rows: [[nil, nil, nil, nil, true, true]]} =
             Repo.query!("""
             SELECT to_regclass('projects'), to_regclass('project_repos'),
                    to_regclass('repo_credentials'), to_regclass('project_facts'),
                    to_regclass('facts') IS NOT NULL, to_regclass('bus_gitea_cards') IS NOT NULL
             """)

    assert %{rows: []} =
             Repo.query!("""
             SELECT table_name, column_name FROM information_schema.columns
             WHERE table_schema = 'public' AND (
                (table_name IN ('documents', 'tasks', 'requirements', 'reviews', 'publish_webhook_rules')
                   AND column_name = 'project_id')
                OR (table_name = 'publish_webhook_rules' AND column_name = 'scope')
                OR (table_name = 'links' AND column_name = 'target_slug')
             )
             """)
  end

  test "flat writes and reads need no project, and the retired routes are gone", %{conn: conn} do
    stub_with(DocumentsMock, Documents)
    stub_with(TasksMock, Tasks)

    assert %{"data" => %{"id" => requirement_id}} =
             conn |> post(~p"/api/v1/requirements", %{title: "Root"}) |> json_response(201)

    assert %{"data" => %{"id" => document_id}} =
             conn
             |> post(~p"/api/v1/documents", %{scope: "native", title: "Notes", markdown: ""})
             |> json_response(201)

    assert %{"data" => %{"id" => ^document_id, "latest_revision" => %{"title" => "Notes"}}} =
             conn |> get(~p"/api/v1/documents/#{document_id}") |> json_response(200)

    assert %{"data" => %{"id" => task_id, "requirement_id" => ^requirement_id}} =
             conn
             |> post(~p"/api/v1/tasks", %{title: "Work", requirement_id: requirement_id})
             |> json_response(201)

    for {path, id} <- [
          {~p"/api/v1/requirements/#{requirement_id}", requirement_id},
          {~p"/api/v1/tasks/#{task_id}", task_id}
        ] do
      assert %{"data" => %{"id" => ^id} = row} = conn |> get(path) |> json_response(200)
      refute Map.has_key?(row, "project_id")
      refute Map.has_key?(row, "project")
    end

    assert %{"data" => %{"total" => 1}} =
             conn |> get(~p"/api/v1/tasks/stats") |> json_response(200)

    for path <- [
          "/api/v1/projects",
          "/api/v1/projects/personal/requirements",
          "/api/v1/projects/personal/tasks"
        ] do
      assert response(get(conn, path), 404)
    end

    assert response(post(conn, "/api/v1/documents/#{document_id}/refile", %{}), 404)
  end
end
