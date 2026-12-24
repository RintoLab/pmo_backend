defmodule RintoPMOWeb.V1.RequirementControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Documents
  alias RintoPMO.Documents.Scope
  alias RintoPMO.Repo
  alias RintoPMO.Requirements
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Requirements.Tree

  test "lists compute stages from direct unarchived documents with task > plan > spec", %{
    conn: conn
  } do
    entries =
      for {kinds, stage} <- [
            {[], nil},
            {[:general, :rfc], nil},
            {[:spec], "spec"},
            {[:plan, :spec, :plan], "plan"},
            {[:task, :plan, :spec, :task], "task"}
          ] do
        requirement = insert(:requirement)

        for kind <- kinds do
          insert(:document, requirement: requirement, kind: kind)
        end

        insert(:document,
          requirement: requirement,
          kind: :task,
          archived_at: DateTime.utc_now()
        )

        {requirement.id, stage}
      end

    {parent_id, _} = hd(entries)
    child = insert(:requirement, parent_id: parent_id)
    insert(:document, requirement: child, kind: :task, status: :applied)
    other = insert(:requirement, status: :todo)
    insert(:document, requirement: other, kind: :spec, status: :formal)
    insert(:document)

    path = ~p"/api/v1/requirements"
    data = conn |> get(path) |> json_response(200) |> Map.fetch!("data")

    expected = [{other.id, "spec"} | entries]

    assert Map.new(data, &{&1["id"], Map.fetch!(&1, "stage")}) == Map.new(expected)

    children = conn |> get(path, %{parent_id: parent_id}) |> json_response(200)
    assert [%{"id" => id, "stage" => "task"}] = children["data"]
    assert id == child.id

    all = conn |> get(path, %{parent_id: "all"}) |> json_response(200)

    assert Map.new(all["data"], &{&1["id"], &1["stage"]}) ==
             Map.new([{child.id, "task"} | expected])
  end

  test "stage is recomputed after document changes and returned by details and updates", %{
    conn: conn
  } do
    requirement = insert(:requirement)
    insert(:document, requirement: requirement, kind: :spec)
    plan = insert(:document, requirement: requirement, kind: :plan)
    insert(:document_revision, document: plan)
    task = insert(:document, requirement: requirement, kind: :task)

    path = ~p"/api/v1/requirements/#{requirement.id}"

    assert json_response(get(conn, path), 200)["data"]["stage"] == "task"
    updated = conn |> patch(path, %{priority: 2}) |> json_response(200)
    assert updated["data"]["stage"] == "task"
    assert updated["data"]["status"] == "backlog"

    {:ok, _} = Documents.archive_document(task)

    assert json_response(get(conn, path), 200)["data"]["stage"] == "plan"

    plan_info = Documents.get_document!(plan.id)

    conn
    |> patch(~p"/api/v1/documents/#{plan.id}", %{
      scope: "requirement",
      scope_binding_id: plan_info.scope_binding_id,
      expected_requirement_id: plan_info.requirement_id,
      base_revision_id: plan_info.latest_revision.id,
      expected_status: to_string(plan_info.status),
      expected_mode: to_string(Scope.effective_mode(plan_info)),
      kind: "general"
    })
    |> json_response(200)

    assert json_response(get(conn, path), 200)["data"]["stage"] == "spec"
  end

  test "the list endpoint sort on the server with stable ties and parent filtering", %{
    conn: conn
  } do
    old = ~U[2026-01-01 00:00:00.000000Z]
    recent = ~U[2026-02-01 00:00:00.000000Z]
    latest = ~U[2026-03-01 00:00:00.000000Z]
    a = insert(:requirement, priority: 1, inserted_at: old, updated_at: latest)

    b =
      insert(:requirement, priority: 5, inserted_at: recent, updated_at: recent)

    c =
      insert(:requirement, priority: 1, inserted_at: recent, updated_at: recent)

    d =
      insert(:requirement, priority: 1, inserted_at: recent, updated_at: recent)

    ties = Enum.sort([c.id, d.id], :desc)
    created = Enum.sort([b.id, c.id, d.id], :desc) ++ [a.id]
    insert(:requirement, archived_at: latest, priority: 1)
    child = insert(:requirement, parent_id: a.id, priority: 2)

    path = ~p"/api/v1/requirements"

    for {sort, expected} <- [
          {"created", created},
          {"updated", [a.id | Enum.sort([b.id, c.id, d.id], :desc)]},
          {"priority", ties ++ [a.id, b.id]}
        ] do
      response = conn |> get(path, %{sort: sort}) |> json_response(200)
      assert Enum.map(response["data"], & &1["id"]) == expected
    end

    response = conn |> get(path) |> json_response(200)
    assert Enum.map(response["data"], & &1["id"]) == created
    response = conn |> get(path, %{sort: "priority", parent_id: "all"}) |> json_response(200)
    assert Enum.map(response["data"], & &1["id"]) == ties ++ [a.id, child.id, b.id]
    response = conn |> get(path, %{sort: "updated", parent_id: a.id}) |> json_response(200)
    assert Enum.map(response["data"], & &1["id"]) == [child.id]
  end

  test "both list endpoints reject unsupported sort values", %{conn: conn} do
    path = ~p"/api/v1/requirements"

    for sort <- ["", "title", "priority desc", ["priority"]] do
      response = conn |> get(path, %{sort: sort}) |> json_response(400)
      assert response["details"]["sort"] == ["is invalid"]
    end
  end

  test "priority is returned by all reads and can be changed on active requirements", %{
    conn: conn
  } do
    requirement = insert(:requirement, status: :in_progress, priority: 4)

    updated =
      conn
      |> patch(~p"/api/v1/requirements/#{requirement.id}", %{priority: 1})
      |> json_response(200)

    assert updated["data"]["priority"] == 1
    assert updated["data"]["status"] == "in_progress"
    shown = conn |> get(~p"/api/v1/requirements/#{requirement.id}") |> json_response(200)
    assert shown["data"]["priority"] == 1
    listed = conn |> get(~p"/api/v1/requirements") |> json_response(200)
    assert hd(listed["data"])["priority"] == 1

    invalid =
      conn
      |> patch(~p"/api/v1/requirements/#{requirement.id}", %{priority: 6})
      |> json_response(422)

    assert invalid["details"]["priority"]
  end

  test "flat endpoints create roots and children, browse by parent and edit by id", %{
    conn: conn
  } do
    root =
      conn
      |> post(~p"/api/v1/requirements", %{title: "Account"})
      |> json_response(201)
      |> Map.fetch!("data")

    refute Map.has_key?(root, "project_id")
    assert root["documents"] == []
    assert Map.fetch!(root, "stage") == nil
    assert root["parent_id"] == nil

    child =
      conn
      |> post(~p"/api/v1/requirements", %{
        parent_id: root["id"],
        title: "SMS",
        description: "## Goal\n\nPreserve Markdown"
      })
      |> json_response(201)
      |> Map.fetch!("data")

    assert child["parent_id"] == root["id"]
    shown = conn |> get(~p"/api/v1/requirements/#{root["id"]}") |> json_response(200)
    assert shown["data"]["child_count"] == 1

    children =
      conn |> get(~p"/api/v1/requirements?parent_id=#{root["id"]}") |> json_response(200)

    assert Enum.map(children["data"], & &1["id"]) == [child["id"]]
    refute Map.has_key?(hd(children["data"]), "documents")
    all = conn |> get(~p"/api/v1/requirements?parent_id=all") |> json_response(200)
    assert length(all["data"]) == 2

    path = ~p"/api/v1/requirements/#{child["id"]}"

    updated =
      conn
      |> patch(path, %{title: "New title", base_body_revision_id: child["body_revision_id"]})
      |> json_response(200)

    assert updated["data"]["description"] == child["description"]

    cleared =
      conn
      |> patch(path, %{
        description: "",
        base_body_revision_id: updated["data"]["body_revision_id"]
      })
      |> json_response(200)

    assert cleared["data"]["title"] == "New title"
    assert cleared["data"]["description"] == ""
    assert cleared["data"]["documents"] == []
  end

  test "creation preserves parent and draft guards", %{
    conn: conn
  } do
    {:ok, parent} = RintoPMO.Factory.create_requirement_fixture(%{title: "Parent"})

    path = ~p"/api/v1/requirements/#{parent.id}"
    assert json_response(patch(conn, path, %{parent_id: nil}), 422)["details"]["parent_id"]

    move(conn, parent.id, 1, "done")

    assert json_response(
             patch(conn, path, %{title: "Renamed", base_body_revision_id: parent.body_revision_id}),
             200
           )["data"]["title"] ==
             "Renamed"

    response = post(conn, ~p"/api/v1/requirements", %{parent_id: parent.id, title: "No"})
    assert json_response(response, 422)["details"]["parent_id"]

    {:ok, archived} = RintoPMO.Factory.create_requirement_fixture(%{title: "Archived"})
    move(conn, archived.id, 1, "cancelled")
    {:ok, _} = Requirements.archive_requirement(archived)
    response = post(conn, ~p"/api/v1/requirements", %{parent_id: archived.id, title: "No"})
    assert json_response(response, 422)["details"]["parent_id"]
  end

  test "flat routes report missing ids and require authentication", %{conn: conn} do
    id = UUIDv7.generate()

    for action <- [
          fn -> get(conn, ~p"/api/v1/requirements/#{id}") end,
          fn -> patch(conn, ~p"/api/v1/requirements/#{id}", %{title: "No"}) end,
          fn -> post(conn, ~p"/api/v1/requirements", %{parent_id: id, title: "No"}) end,
          fn -> get(conn, ~p"/api/v1/requirements?parent_id=#{id}") end
        ] do
      assert_error_sent 404, action
    end

    assert json_response(get(conn, ~p"/api/v1/requirements/invalid"), 400)["details"]["id"]

    assert json_response(get(conn, ~p"/api/v1/requirements?parent_id=invalid"), 400)["details"][
             "parent_id"
           ]

    assert json_response(get(build_conn(), ~p"/api/v1/requirements/#{id}"), 401)

    assert json_response(
             post(build_conn(), ~p"/api/v1/requirements", %{parent_id: id, title: "No"}),
             401
           )

    assert json_response(patch(build_conn(), ~p"/api/v1/requirements/#{id}", %{title: "No"}), 401)
  end

  test "detail includes every direct document summary, without bodies, descendants or archives",
       %{
         conn: conn,
         current_actor: actor
       } do
    stub_with(RintoPMO.DocumentsMock, Documents)
    {:ok, root} = RintoPMO.Factory.create_requirement_fixture(%{title: "Root"})

    {:ok, child} =
      RintoPMO.Factory.create_requirement_fixture(%{title: "Child", parent_id: root.id})

    {:ok, sibling} = RintoPMO.Factory.create_requirement_fixture(%{title: "Sibling"})

    documents =
      for kind <- ~w(general rfc spec plan task spec) do
        {:ok, document} =
          Documents.create_document(%{
            requirement_id: root.id,
            kind: kind,
            title: "Title #{kind}",
            actor_id: actor.id,
            markdown: "## Body\n\nRead separately"
          })

        document
      end

    for requirement <- [child, sibling] do
      {:ok, _} =
        Documents.create_document(%{
          requirement_id: requirement.id,
          actor_id: actor.id,
          title: "Other"
        })
    end

    {:ok, hidden} =
      Documents.create_document(%{requirement_id: root.id, actor_id: actor.id, title: "Archived"})

    {:ok, _} = Documents.archive_document(hidden)

    shown =
      conn |> get(~p"/api/v1/requirements/#{root.id}") |> json_response(200) |> Map.fetch!("data")

    assert Enum.map(shown["documents"], & &1["id"]) == Enum.reverse(Enum.map(documents, & &1.id))

    assert Enum.all?(shown["documents"], fn document ->
             document["requirement_id"] == root.id && document["status"] == "draft" &&
               String.starts_with?(document["latest_revision"]["title"], "Title ") &&
               not Map.has_key?(document["latest_revision"], "blocks")
           end)

    document = hd(documents)
    body = conn |> get(~p"/api/v1/documents/#{document.id}") |> json_response(200)

    assert Enum.find(body["data"]["latest_revision"]["blocks"], &(&1["role"] == "body"))[
             "content"
           ] =~ "Read separately"

    listed = conn |> get(~p"/api/v1/requirements") |> json_response(200)
    assert Enum.all?(listed["data"], &(not Map.has_key?(&1, "documents")))
  end

  test "creates a draft without repositories and edits its description", %{
    conn: conn
  } do
    created = post(conn, ~p"/api/v1/requirements", %{title: "  第三方登录  "})
    data = json_response(created, 201)["data"]
    id = data["id"]
    assert data["title"] == "第三方登录"
    assert data["description"] == ""
    assert Map.fetch!(data, "stage") == nil
    assert data["status"] == "backlog"
    assert data["archived_at"] == nil
    refute Map.has_key?(data, "repo_ids")

    updated =
      patch(conn, ~p"/api/v1/requirements/#{id}", %{
        description: "目标与验收背景",
        base_body_revision_id: data["body_revision_id"]
      })

    assert json_response(updated, 200)["data"]["description"] == "目标与验收背景"
    assert json_response(updated, 200)["data"]["title"] == "第三方登录"

    cleared =
      patch(conn, ~p"/api/v1/requirements/#{id}", %{
        description: "",
        base_body_revision_id: json_response(updated, 200)["data"]["body_revision_id"]
      })

    assert json_response(cleared, 200)["data"]["description"] == ""
  end

  test "lists only unarchived requirements", %{
    conn: conn
  } do
    {:ok, first} = RintoPMO.Factory.create_requirement_fixture(%{title: "First"})
    {:ok, second} = RintoPMO.Factory.create_requirement_fixture(%{title: "Second"})
    {:ok, hidden} = RintoPMO.Factory.create_requirement_fixture(%{title: "Archived"})
    move(conn, hidden.id, 1, "cancelled")
    {:ok, _archived} = Requirements.archive_requirement(hidden)

    listed = get(conn, ~p"/api/v1/requirements")
    assert Enum.map(json_response(listed, 200)["data"], & &1["id"]) == [second.id, first.id]
  end

  test "overview lists roots with child counts and keeps archives hidden",
       %{
         conn: conn
       } do
    {:ok, first} = RintoPMO.Factory.create_requirement_fixture(%{title: "First project"})

    {:ok, child} =
      RintoPMO.Factory.create_requirement_fixture(%{title: "Child", parent_id: first.id})

    {:ok, hidden_child} =
      RintoPMO.Factory.create_requirement_fixture(%{title: "Archived child", parent_id: first.id})

    move(conn, hidden_child.id, 1, "cancelled")
    {:ok, _} = Requirements.archive_requirement(hidden_child)
    {:ok, hidden} = RintoPMO.Factory.create_requirement_fixture(%{title: "Archived root"})
    move(conn, hidden.id, 1, "cancelled")
    {:ok, _} = Requirements.archive_requirement(hidden)
    {:ok, second} = RintoPMO.Factory.create_requirement_fixture(%{title: "Second project"})

    data = conn |> get(~p"/api/v1/requirements") |> json_response(200) |> Map.fetch!("data")
    assert Enum.map(data, & &1["id"]) == [second.id, first.id]
    assert Enum.map(data, & &1["child_count"]) == [0, 1]
    assert Enum.all?(data, &is_nil(&1["parent_id"]))

    children =
      conn
      |> get(~p"/api/v1/requirements?parent_id=#{first.id}")
      |> json_response(200)

    assert Enum.map(children["data"], & &1["id"]) == [child.id]
  end

  test "rejects blank titles, overlong titles and null descriptions", %{
    conn: conn
  } do
    for attrs <- [
          %{},
          %{title: " \n "},
          %{title: String.duplicate("x", 256)},
          %{title: "OK", description: nil}
        ] do
      invalid = post(conn, ~p"/api/v1/requirements", attrs)
      assert json_response(invalid, 422)["error"] == "validation_error"
    end
  end

  test "legacy metadata writes cannot bypass the explicit state command", %{
    conn: conn
  } do
    {:ok, child} = RintoPMO.Factory.create_requirement_fixture(%{title: "No bypass"})
    path = ~p"/api/v1/requirements/#{child.id}"

    for status <- [
          "in_design",
          "in_progress",
          "done",
          "backlog",
          nil,
          "paused",
          "cancelled"
        ] do
      assert json_response(patch(conn, path, %{status: status}), 422)["details"]["status"]
    end

    assert conn
           |> post(~p"/api/v1/requirements", %{
             title: "No",
             status: "in_progress"
           })
           |> json_response(422)

    assert %{"sequence" => 2, "to_status" => "in_design"} = move(conn, child.id, 1, "in_design")

    assert %{"sequence" => 3, "to_status" => "backlog"} =
             move(conn, child.id, 2, "backlog")

    assert Repo.get!(Requirement, child.id).status == :backlog
  end

  test "todo is visible through existing reads and still open for children", %{
    conn: conn
  } do
    {:ok, parent} = RintoPMO.Factory.create_requirement_fixture(%{title: "Parent"})
    path = ~p"/api/v1/requirements/#{parent.id}"

    move(conn, parent.id, 1, "in_design")
    move(conn, parent.id, 2, "todo")
    assert json_response(get(conn, path), 200)["data"]["status"] == "todo"
    listed = json_response(get(conn, ~p"/api/v1/requirements"), 200)["data"]
    assert Enum.find(listed, &(&1["id"] == parent.id))["status"] == "todo"

    child = post(conn, ~p"/api/v1/requirements", %{parent_id: parent.id, title: "Child"})
    child_id = json_response(child, 201)["data"]["id"]
    tree = Tree.load()
    assert Tree.open?(Requirements.get_requirement!(parent.id))
    assert Tree.descendants(tree, [parent.id], true) == Enum.sort([parent.id, child_id])

    move(conn, child_id, 1, "cancelled")
    {:ok, _} = Requirements.archive_requirement(Requirements.get_requirement!(child_id))
    move(conn, parent.id, 3, "cancelled")
    {:ok, archived} = Requirements.archive_requirement(Requirements.get_requirement!(parent.id))
    refute Tree.open?(archived)
    assert json_response(patch(conn, path, %{status: "in_design"}), 422)
  end

  test "clients cannot change archive timestamps", %{
    conn: conn
  } do
    {:ok, requirement} = RintoPMO.Factory.create_requirement_fixture(%{title: "Draft"})

    for attrs <- [%{archived_at: "2026-10-01T00:00:00Z"}] do
      created =
        post(
          conn,
          ~p"/api/v1/requirements",
          Map.put(attrs, :title, "Invalid")
        )

      assert json_response(created, 422)["error"] == "validation_error"

      updated =
        patch(conn, ~p"/api/v1/requirements/#{requirement.id}", attrs)

      assert json_response(updated, 422)["error"] == "validation_error"
    end

    assert Repo.get!(Requirement, requirement.id).status == :backlog
  end

  test "archive is idempotent, retains the direct link and prevents stale edits", %{
    conn: conn
  } do
    {:ok, requirement} = RintoPMO.Factory.create_requirement_fixture(%{title: "Keep history"})
    path = ~p"/api/v1/requirements/#{requirement.id}"
    assert json_response(delete(conn, path), 422)["details"]["status"]
    move(conn, requirement.id, 1, "cancelled")
    assert response(delete(conn, path), 204) == ""
    archived_at = Repo.get!(Requirement, requirement.id).archived_at
    assert archived_at
    assert response(delete(conn, path), 204) == ""
    assert Repo.get!(Requirement, requirement.id).archived_at == archived_at

    shown = json_response(get(conn, path), 200)["data"]
    assert shown["title"] == "Keep history"
    assert shown["status"] == "cancelled"
    assert shown["archived_at"]

    assert {:error, :validation_error, %{status: [_]}} =
             RintoPMO.Factory.update_requirement(requirement, %{title: "Stale edit"})

    assert json_response(patch(conn, path, %{title: "Invalid"}), 422)["details"]["status"]
  end

  test "description edits do not record a state transition", %{
    conn: conn
  } do
    {:ok, requirement} = RintoPMO.Factory.create_requirement_fixture(%{title: "Original"})
    move(conn, requirement.id, 1, "in_design")

    assert {:ok, changed} =
             RintoPMO.Factory.update_requirement(requirement, %{description: "Clarified"})

    assert changed.status == :in_design
    assert changed.status_sequence == 2
    assert changed.description == "Clarified"
  end

  test "requires authentication" do
    conn = get(build_conn(), ~p"/api/v1/requirements")
    assert json_response(conn, 401)["error"] == "unauthorized"
  end

  test "creates nested requirements and lists one level at a time", %{
    conn: conn
  } do
    base = ~p"/api/v1/requirements"
    root = json_response(post(conn, base, %{title: "Account system"}), 201)["data"]
    assert root["parent_id"] == nil
    assert root["child_count"] == 0

    child =
      json_response(post(conn, base, %{title: "SMS login", parent_id: root["id"]}), 201)["data"]

    grandchild =
      json_response(post(conn, base, %{title: "Verification rules", parent_id: child["id"]}), 201)[
        "data"
      ]

    assert child["parent_id"] == root["id"]
    assert grandchild["parent_id"] == child["id"]

    assert Enum.map(json_response(get(conn, base), 200)["data"], & &1["id"]) == [root["id"]]
    children = json_response(get(conn, base, %{parent_id: root["id"]}), 200)["data"]
    assert Enum.map(children, & &1["id"]) == [child["id"]]
    assert hd(children)["child_count"] == 1
    assert length(json_response(get(conn, base, %{parent_id: "all"}), 200)["data"]) == 3
    assert length(json_response(get(conn, base, %{parent_id: "none"}), 200)["data"]) == 1
    assert json_response(get(conn, base <> "/" <> root["id"]), 200)["data"]["child_count"] == 1

    assert json_response(
             patch(conn, base <> "/" <> root["id"], %{
               description: "Revised",
               base_body_revision_id: root["body_revision_id"]
             }),
             200
           )[
             "data"
           ]["child_count"] == 1
  end

  test "rejects invalid and missing parents", %{conn: conn} do
    base = ~p"/api/v1/requirements"

    for parent_id <- ["", "invalid"] do
      response = post(conn, base, %{title: "Invalid child", parent_id: parent_id})
      assert json_response(response, 400)["details"]["parent_id"]
    end

    assert Requirements.list_requirements(:all) == []
    assert json_response(get(conn, base, %{parent_id: "invalid"}), 400)["details"]["parent_id"]
    assert_error_sent 404, fn -> get(conn, base, %{parent_id: UUIDv7.generate()}) end
  end

  test "PATCH edits metadata but not status on done and cancelled requirements until archived",
       %{conn: conn} do
    for status <- ~w(done cancelled) do
      {:ok, requirement} = RintoPMO.Factory.create_requirement_fixture(%{title: "Before"})
      path = ~p"/api/v1/requirements/#{requirement.id}"
      move(conn, requirement.id, 1, status)

      assert %{
               "data" => %{
                 "title" => "After",
                 "description" => "Edited",
                 "priority" => 4,
                 "status" => ^status,
                 "status_sequence" => 2
               }
             } =
               conn
               |> patch(path, %{
                 title: "After",
                 description: "Edited",
                 priority: 4,
                 base_body_revision_id: requirement.body_revision_id
               })
               |> json_response(200)

      assert patch(conn, path, %{status: "todo"})
             |> json_response(422)
             |> get_in(["details", "status"])

      assert response(delete(conn, path), 204)

      assert %{"details" => %{"status" => ["archived requirements cannot be edited"]}} =
               conn |> patch(path, %{title: "Rejected"}) |> json_response(422)

      assert %{"data" => %{"title" => "After", "status" => ^status, "status_sequence" => 2}} =
               conn |> get(path) |> json_response(200)
    end
  end

  test "parent ownership cannot be changed or cleared through metadata updates", %{
    conn: conn
  } do
    {:ok, root} = RintoPMO.Factory.create_requirement_fixture(%{title: "Root"})

    {:ok, child} =
      RintoPMO.Factory.create_requirement_fixture(%{title: "Child", parent_id: root.id})

    for {target, parent_id} <- [{root, root.id}, {root, child.id}, {child, nil}] do
      path = ~p"/api/v1/requirements/#{target.id}"

      assert json_response(patch(conn, path, %{parent_id: parent_id}), 422)["details"][
               "parent_id"
             ]
    end

    assert Repo.get!(Requirement, root.id).parent_id == nil
    assert Repo.get!(Requirement, child.id).parent_id == root.id
  end

  test "archiving never hides an unarchived subtree", %{conn: conn} do
    {:ok, root} = RintoPMO.Factory.create_requirement_fixture(%{title: "Root"})

    {:ok, child} =
      RintoPMO.Factory.create_requirement_fixture(%{title: "Child", parent_id: root.id})

    {:ok, grandchild} =
      RintoPMO.Factory.create_requirement_fixture(%{title: "Grandchild", parent_id: child.id})

    base = ~p"/api/v1/requirements"

    for requirement <- [root, child] do
      move(conn, requirement.id, 1, "cancelled")

      assert json_response(delete(conn, base <> "/" <> requirement.id), 422)["details"][
               "children"
             ]

      assert Repo.get!(Requirement, requirement.id).archived_at == nil
    end

    move(conn, grandchild.id, 1, "cancelled")

    for requirement <- [grandchild, child, root] do
      assert response(delete(conn, base <> "/" <> requirement.id), 204) == ""
      shown = json_response(get(conn, base <> "/" <> requirement.id), 200)["data"]
      assert shown["parent_id"] == requirement.parent_id
      assert shown["child_count"] == 0
      assert shown["archived_at"]
    end
  end

  test "an archived or closed parent cannot receive new children", %{conn: conn} do
    for status <- ~w(done cancelled) do
      {:ok, parent} = RintoPMO.Factory.create_requirement_fixture(%{title: "Parent"})
      move(conn, parent.id, 1, status)
      attrs = %{title: "Child", parent_id: parent.id}

      assert %{"details" => %{"parent_id" => ["must have an open ancestry"]}} =
               conn |> post(~p"/api/v1/requirements", attrs) |> json_response(422)

      move(conn, parent.id, 2, "todo")
      assert conn |> post(~p"/api/v1/requirements", attrs) |> json_response(201)
    end

    {:ok, parent} = RintoPMO.Factory.create_requirement_fixture(%{title: "Parent"})
    move(conn, parent.id, 1, "cancelled")
    {:ok, _archived} = Requirements.archive_requirement(parent)

    assert {:error, changeset} =
             RintoPMO.Factory.create_requirement_fixture(%{title: "Child", parent_id: parent.id})

    assert changeset.errors[:parent_id]
  end

  test "an open parent can receive children" do
    {:ok, parent} = RintoPMO.Factory.create_requirement_fixture(%{title: "Parent"})
    parent |> Ecto.Changeset.change(status: :in_progress) |> Repo.update!()

    assert {:ok, _child} =
             RintoPMO.Factory.create_requirement_fixture(%{title: "Child", parent_id: parent.id})
  end

  defp move(conn, id, sequence, status) do
    conn
    |> post(~p"/api/v1/requirements/#{id}/transitions", %{
      command_id: Ecto.UUID.generate(),
      expected_sequence: sequence,
      to_status: status
    })
    |> json_response(200)
    |> Map.fetch!("data")
  end
end
