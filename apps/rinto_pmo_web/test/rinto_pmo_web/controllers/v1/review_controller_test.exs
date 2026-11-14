defmodule RintoPMOWeb.V1.ReviewControllerTest do
  use RintoPMOWeb.ConnCase, async: true
  alias RintoPMO.Reviews

  setup do
    project = insert(:project)
    {:ok, review} = Reviews.create_review(project, %{title: "Review"})
    %{project: project, review: review}
  end

  test "create, list, edit, archive and restore a review", %{
    conn: conn,
    project: project,
    review: review
  } do
    assert %{"data" => %{"documents" => [], "project_id" => project_id}} =
             conn
             |> post("/api/v1/reviews", %{project_slug: project.slug, title: "New"})
             |> json_response(201)

    assert project_id == project.id

    assert %{"data" => [%{"id" => id}]} =
             conn
             |> get("/api/v1/reviews", %{project_slug: project.slug, q: "Review"})
             |> json_response(200)

    assert id == review.id
    path = "/api/v1/reviews/#{review.id}"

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
    path = "/api/v1/reviews/#{review.id}/documents"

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
             conn |> get("/api/v1/reviews/#{review.id}") |> json_response(200)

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
    assert conn |> post("/api/v1/reviews", %{title: "Missing project"}) |> json_response(400)

    for params <- [%{archived: "maybe"}, %{q: ["bad"]}, %{project_slug: ""}] do
      assert conn |> get("/api/v1/reviews", params) |> json_response(400)
    end

    path = "/api/v1/reviews/#{review.id}/documents"
    assert conn |> post(path, %{title: " "}) |> json_response(422)
    {:ok, doc} = Reviews.create_document(review.id, %{title: "Notes"})

    assert %{"details" => %{"base_version" => [_]}} =
             conn |> patch(path <> "/#{doc.id}", %{markdown: "No guard"}) |> json_response(422)

    assert_error_sent 404, fn ->
      get(conn, "/api/v1/reviews/#{UUIDv7.generate()}/documents/#{doc.id}")
    end

    assert_error_sent 400, fn -> get(conn, "/api/v1/reviews/not-a-uuid") end
  end
end
