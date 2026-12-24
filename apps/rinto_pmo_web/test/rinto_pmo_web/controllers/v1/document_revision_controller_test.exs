defmodule RintoPMOWeb.V1.DocumentRevisionControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.DocumentsMock

  test "GET revisions lists immutable revision summaries", %{conn: conn} do
    document = expect_document()
    revision = %{document.latest_revision | title: "Draft"}

    expect(DocumentsMock, :list_revisions, fn ^document -> [revision] end)

    conn = get(conn, ~p"/api/v1/documents/#{document.id}/revisions")

    assert [%{"id" => id, "title" => "Draft"} = data] = json_response(conn, 200)["data"]
    assert id == revision.id
    refute Map.has_key?(data, "blocks")
  end

  test "GET revisions/:revision_id shows ordered blocks with cache-control: no-store", %{
    conn: conn
  } do
    document = insert(:document)
    revision = insert(:document_revision, document: document, title: "Draft")
    block = insert(:document_block, revision: revision)

    conn = get(conn, ~p"/api/v1/documents/#{document.id}/revisions/#{revision.id}")

    assert "no-store" in get_resp_header(conn, "cache-control")
    assert %{"blocks" => [%{"block_id" => block_id}]} = json_response(conn, 200)["data"]
    assert block_id == block.block_id
  end

  test "PUT content creates a new snapshot", %{conn: conn} do
    document = expect_document()
    parent = document.latest_revision
    revision = insert_revision_after(parent, document: document, title: parent.title)
    revision = %{revision | blocks: []}

    params = %{
      "base_revision_id" => parent.id,
      "block_ops" => []
    }

    expect(DocumentsMock, :update_scoped_content, fn ^document, _actor, ^params ->
      {:ok, %{outcome: :published, revision: revision}}
    end)

    conn = put(conn, ~p"/api/v1/documents/#{document.id}/content", params)

    assert %{"id" => id, "parent_id" => parent_id, "blocks" => []} =
             json_response(conn, 201)["data"]["revision"]

    assert id == revision.id
    assert parent_id == parent.id
  end

  # The controller passes token identity separately from editing parameters.
  test "PUT content passes the authenticated actor separately", %{
    conn: conn,
    current_actor: current_actor
  } do
    document = expect_document()
    parent = document.latest_revision
    revision = %{insert_revision_after(parent, document: document) | blocks: []}
    impostor = insert(:actor)

    expect(DocumentsMock, :update_scoped_content, fn ^document, ^current_actor, attrs ->
      assert hd(attrs["block_ops"])["actor_id"] == impostor.id
      {:ok, %{outcome: :published, revision: revision}}
    end)

    conn =
      put(conn, ~p"/api/v1/documents/#{document.id}/content", %{
        "base_revision_id" => parent.id,
        "block_ops" => [
          %{
            "op" => "update",
            "block_id" => UUIDv7.generate(),
            "actor_id" => impostor.id,
            "content" => "Tighter"
          },
          %{"op" => "insert_after", "after_block_id" => nil, "content" => "New"}
        ]
      })

    assert json_response(conn, 201)["data"]["revision"]["id"] == revision.id
  end

  # A `block_ops` that is not a list is the context's error to name; rewriting
  # it here would turn one bad shape into a different bad shape.
  test "PUT content leaves a malformed block_ops for the context to refuse", %{conn: conn} do
    document = expect_document()

    expect(DocumentsMock, :update_scoped_content, fn ^document, _actor, attrs ->
      assert attrs["block_ops"] == "not a list"
      {:error, :invalid_block_op, %{index: nil}}
    end)

    conn =
      put(conn, ~p"/api/v1/documents/#{document.id}/content", %{
        "base_revision_id" => document.latest_revision.id,
        "block_ops" => "not a list"
      })

    assert %{"error" => "invalid_block_op"} = json_response(conn, 422)
  end

  test "PUT content renders stale document conflicts", %{conn: conn} do
    document = expect_document()
    current_revision_id = document.latest_revision.id
    params = %{"base_revision_id" => UUIDv7.generate(), "block_ops" => []}

    expect(DocumentsMock, :update_scoped_content, fn ^document, _actor, ^params ->
      {:error, :stale_document, %{current_revision_id: current_revision_id}}
    end)

    conn = put(conn, ~p"/api/v1/documents/#{document.id}/content", params)

    assert %{
             "error" => "stale_document",
             "details" => %{"current_revision_id" => ^current_revision_id}
           } = json_response(conn, 409)
  end

  test "POST commit rejects legacy single-document commit in favor of publication preview and confirm",
       %{conn: conn} do
    document = insert(:document)

    conn =
      post(conn, ~p"/api/v1/documents/#{document.id}/commit", %{
        "base_revision_id" => UUIDv7.generate(),
        "proposal_ids" => [UUIDv7.generate()]
      })

    assert %{
             "error" => "validation_error",
             "details" => %{"action" => ["use publication preview and confirmation"]}
           } = json_response(conn, 422)
  end

  defp expect_document do
    document = insert(:document)
    revision = insert(:document_revision, document: document, title: "Draft")
    document = %{document | latest_revision: %{revision | blocks: []}}

    expect(DocumentsMock, :get_document!, fn id ->
      assert id == document.id
      document
    end)

    document
  end
end
