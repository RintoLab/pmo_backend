defmodule RintoPMOWeb.V1.WorksetControllerTest do
  use RintoPMOWeb.ConnCase, async: true
  alias RintoPMO.Reviews

  setup do
    {:ok, review} = Reviews.create_review(%{title: "Review"})
    %{review: review}
  end

  test "new and legacy routes share documents while preserving their response contracts", %{
    conn: conn,
    review: %{id: id}
  } do
    path = "/api/v1/worksets/#{id}/documents"

    assert %{"data" => %{"id" => document_id, "workset_id" => ^id} = document} =
             conn
             |> post(path, %{title: "Investigation", markdown: "Evidence"})
             |> json_response(201)

    refute Map.has_key?(document, "review_id")

    assert %{"data" => %{"review_id" => ^id} = legacy} =
             conn
             |> get("/api/v1/reviews/#{id}/documents/#{document_id}")
             |> json_response(200)

    refute Map.has_key?(legacy, "workset_id")

    assert %{"data" => %{"documents" => [%{"workset_id" => ^id}]}} =
             conn |> get("/api/v1/worksets/#{id}") |> json_response(200)

    assert %{"data" => [%{"workset_id" => ^id}]} =
             conn |> get(path) |> json_response(200)
  end

  test "meta can be saved and discovered in REST lists without reading documents", %{
    conn: conn,
    review: review
  } do
    assert %{"data" => %{"meta" => %{}}} =
             conn |> get("/api/v1/worksets/#{review.id}") |> json_response(200)

    meta = %{"repository" => "rinto/pmo", "branch" => "main", "refs" => ["task-1", nil]}

    assert %{"data" => %{"id" => id, "meta" => ^meta}} =
             conn
             |> post("/api/v1/worksets", %{title: "Selected review", meta: meta})
             |> json_response(201)

    assert %{"data" => [%{"id" => ^id, "meta" => ^meta}]} =
             conn |> get("/api/v1/worksets", %{q: "Selected"}) |> json_response(200)

    path = "/api/v1/worksets/#{id}"

    assert %{"data" => %{"meta" => ^meta}} =
             conn |> patch(path, %{description: "Updated"}) |> json_response(200)

    for replacement <- [%{"purpose" => "Follow-up"}, ["main", 1], false, 0, "", nil] do
      assert %{"data" => %{"meta" => ^replacement}} =
               conn |> patch(path, %{meta: replacement}) |> json_response(200)

      assert %{"data" => [%{"meta" => ^replacement}]} =
               conn |> get("/api/v1/worksets", %{q: "Selected"}) |> json_response(200)
    end

    assert %{"details" => %{"meta" => [_]}} =
             conn |> patch(path, %{meta: %{"invalid" => "nul\0"}}) |> json_response(422)
  end

  test "completion status can be changed and filtered independently of archiving", %{
    conn: conn,
    review: review
  } do
    path = "/api/v1/worksets/#{review.id}"

    assert %{"data" => %{"status" => "completed", "archived_at" => nil}} =
             conn |> patch(path, %{status: "completed"}) |> json_response(200)

    assert %{"data" => []} =
             conn |> get("/api/v1/worksets", %{status: "open"}) |> json_response(200)

    assert %{"data" => [%{"status" => "completed"}]} =
             conn |> get("/api/v1/worksets", %{status: "completed"}) |> json_response(200)

    assert response(delete(conn, path), 204) == ""

    assert %{"error" => "review_archived"} =
             conn |> patch(path, %{status: "open"}) |> json_response(409)

    assert %{"data" => [%{"status" => "completed"}]} =
             conn
             |> get("/api/v1/worksets", %{status: "completed", archived: true})
             |> json_response(200)

    assert %{"data" => %{"status" => "completed"}} =
             conn |> post(path <> "/restore") |> json_response(200)

    assert %{"data" => %{"status" => "open"}} =
             conn |> patch(path, %{status: "open"}) |> json_response(200)

    assert %{"details" => %{"status" => [_]}} =
             conn |> patch(path, %{status: "invalid"}) |> json_response(422)
  end

  test "create, list, edit, archive and restore a review", %{
    conn: conn,
    review: review
  } do
    assert %{"data" => %{"documents" => [], "status" => "open"} = created} =
             conn
             |> post("/api/v1/worksets", %{title: "New"})
             |> json_response(201)

    refute Map.has_key?(created, "project_id")
    refute Map.has_key?(created, "project")

    assert %{"data" => [%{"id" => id}]} =
             conn
             |> get("/api/v1/worksets", %{status: "open", q: "Review"})
             |> json_response(200)

    assert id == review.id
    path = "/api/v1/worksets/#{review.id}"

    assert %{"data" => %{"description" => "Plan"}} =
             conn |> patch(path, %{description: "Plan"}) |> json_response(200)

    assert response(delete(conn, path), 204) == ""
    assert %{"data" => %{"archived_at" => archived}} = conn |> get(path) |> json_response(200)
    assert archived

    assert %{"error" => "review_archived"} =
             conn |> post(path <> "/documents", %{title: "Blocked"}) |> json_response(409)

    assert %{"data" => %{"archived_at" => nil}} =
             conn |> post(path <> "/restore") |> json_response(200)
  end

  test "documents update directly and history is scoped; the ordinary library remains empty", %{
    conn: conn,
    review: review
  } do
    path = "/api/v1/worksets/#{review.id}/documents"

    doc =
      conn
      |> post(path, %{title: "Notes", markdown: "# Initial"})
      |> json_response(201)
      |> Map.fetch!("data")

    assert doc["version"] == 1
    refute Map.has_key?(doc, "status")
    expect(RintoPMO.DocumentsMock, :list_documents, &RintoPMO.Documents.list_documents/1)
    assert %{"data" => []} = conn |> get("/api/v1/documents") |> json_response(200)

    assert %{"data" => %{"documents" => [summary]}} =
             conn |> get("/api/v1/worksets/#{review.id}") |> json_response(200)

    refute Map.has_key?(summary, "markdown")
    item = path <> "/#{doc["id"]}"

    assert %{"data" => %{"markdown" => "# Saved", "version" => 2}} =
             conn |> patch(item, %{base_version: 1, markdown: "# Saved"}) |> json_response(200)

    assert %{"error" => "stale_review_document"} =
             conn |> patch(item, %{base_version: 1, markdown: "stale"}) |> json_response(409)

    assert %{"data" => [second, first]} = conn |> get(item <> "/revisions") |> json_response(200)
    refute Map.has_key?(second, "markdown")

    assert %{"data" => %{"markdown" => "# Initial"}} =
             conn |> get(item <> "/revisions/#{first["id"]}") |> json_response(200)

    assert %{"data" => [%{"id" => found}]} =
             conn |> get(path, %{q: "Saved"}) |> json_response(200)

    assert found == doc["id"]
  end

  test "invalid filters, empty titles and missing versions have actionable errors", %{
    conn: conn,
    review: review
  } do
    assert conn
           |> post("/api/v1/worksets", %{title: "Invalid", status: "pending"})
           |> json_response(422)

    for params <- [%{archived: "maybe"}, %{q: ["bad"]}, %{status: "pending"}] do
      assert conn |> get("/api/v1/worksets", params) |> json_response(400)
    end

    path = "/api/v1/worksets/#{review.id}/documents"
    assert conn |> post(path, %{title: " "}) |> json_response(422)
    {:ok, doc} = RintoPMO.LegacyDraftFixture.create(review.id, %{title: "Notes"})

    assert %{"details" => %{"base_version" => [_]}} =
             conn |> patch(path <> "/#{doc.id}", %{markdown: "No guard"}) |> json_response(422)

    assert %{"error" => "not_found"} =
             conn
             |> get("/api/v1/worksets/#{UUIDv7.generate()}/documents/#{doc.id}")
             |> json_response(404)

    assert_error_sent 400, fn -> get(conn, "/api/v1/worksets/not-a-uuid") end
  end
end
