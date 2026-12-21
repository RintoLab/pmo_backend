defmodule RintoPMOWeb.V1.DraftBookBusinessTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Attachments.Storage
  alias RintoPMO.Documents.{Document, RevisionEvent}
  alias RintoPMO.Repo
  alias RintoPMO.Reviews.ReviewDocument

  test "a dedicated book item shares no public identity, retains exact anchors and reads each version",
       c do
    base = book(c, "book")
    path = base <> "/#{create(c, base, "Starter", "甲🙂甲🙂\r\n\r\n# Second\r\n")["id"]}"
    old = data(get(c.conn, path))
    assert old["content_source"] == "dedicated"
    assert old["creator_id"] == c.current_actor.id
    assert old["markdown"] == "甲🙂甲🙂\r\n\r\n# Second\r\n"
    assert [%{"role" => "title"}, %{"role" => "body", "block_id" => block} | _] = old["blocks"]

    item = Repo.get!(ReviewDocument, old["id"])
    assert item.title == nil and item.markdown == nil and item.document_id != item.id
    refute Repo.get!(Document, item.document_id).is_native
    refute Map.has_key?(old, "document_id")

    rebind = "UPDATE review_documents SET document_id = NULL WHERE id = $1"

    assert {:error,
            %Postgrex.Error{postgres: %{constraint: "review_documents_content_binding_immutable"}}} =
             Repo.query(rebind, [Ecto.UUID.dump!(item.id)], mode: :savepoint)

    legacy_insert = """
    INSERT INTO review_documents (id, review_id, title, markdown, inserted_at, updated_at, content_source)
    VALUES ($1, $2, 'Old binary', '', now(), now(), 'legacy')
    """

    assert {:error,
            %Postgrex.Error{postgres: %{constraint: "review_documents_new_drafts_are_dedicated"}}} =
             Repo.query(
               legacy_insert,
               [Ecto.UUID.dump!(UUIDv7.generate()), Ecto.UUID.dump!(item.review_id)],
               mode: :savepoint
             )

    assert Repo.get_by!(RevisionEvent, document_id: item.document_id).source == :create

    version = path <> "/revisions/" <> old["revision_id"]
    assert data(get(c.conn, version <> "/annotations")) == []

    annotation = %{
      "content" => "Discuss second group",
      "block_id" => block,
      "selection" => %{"start" => 7, "end" => 14, "quote" => "甲🙂"}
    }

    assert %{"error" => "validation_error"} =
             c.conn
             |> post(version <> "/annotations", put_in(annotation, ["selection", "start"], 4))
             |> json_response(422)

    root = data(post(c.conn, version <> "/annotations", annotation), 201)
    assert root["selected_text"] == "甲🙂" and root["revision_id"] == old["revision_id"]
    root_url = version <> "/annotations/" <> root["annotation_id"]
    assert data(post(c.conn, root_url <> "/confirm", %{}))["confirmed_at"]

    assert %{"error" => "draft_book_discussion_closed"} =
             c.conn |> post(root_url <> "/replies", %{content: "closed"}) |> json_response(409)

    assert data(delete(c.conn, root_url <> "/confirm"))["confirmed_at"] == nil

    assert %{"content" => "reply"} =
             data(post(c.conn, root_url <> "/replies", %{content: "reply"}), 201)

    updated = data(patch(c.conn, path, %{base_version: 1, title: "Only title"}))
    assert updated["version"] == 2

    assert Enum.map(updated["blocks"], & &1["block_id"]) ==
             Enum.map(old["blocks"], & &1["block_id"])

    assert data(get(c.conn, version))["title"] == "Starter"
    assert data(get(c.conn, path <> "?page=content"))["revision_id"] == updated["revision_id"]

    assert %{"error" => "not_found"} =
             c.conn
             |> get(
               path <>
                 "/revisions/" <>
                 updated["revision_id"] <> "/annotations/" <> root["annotation_id"]
             )
             |> json_response(404)

    assert %{"error" => "stale_review_document"} =
             c.conn |> patch(path, %{base_version: 1, title: "stale"}) |> json_response(409)

    assert %{"result" => "unchanged", "version" => 2} =
             data(patch(c.conn, path, %{base_version: 2, title: "Only title"}))
  end

  test "reference bytes are available only at the exact position that contains the attachment",
       c do
    file = insert(:attachment, actor: c.current_actor)
    base = book(c, "book")
    item = create(c, base, "No attachments in body", "Body")
    version = base <> "/#{item["id"]}/revisions/#{item["revision_id"]}"

    root =
      data(
        post(c.conn, version <> "/annotations", %{
          content: "[file](rinto://attachment/#{file.id})"
        }),
        201
      )

    assert %{"error" => "not_found"} =
             c.conn |> get(version <> "/attachments/#{file.id}/content") |> json_response(404)

    Req.Test.stub(Storage, fn conn -> Plug.Conn.send_resp(conn, 200, "synthetic bytes") end)

    response =
      get(
        c.conn,
        version <> "/annotations/#{root["annotation_id"]}/attachments/#{file.id}/content"
      )

    assert response(response, 200) == "synthetic bytes"
    assert get_resp_header(response, "cache-control") == ["no-store"]
  end

  test "search filters by authorized current source and refuses an equal-count changed prefix",
       c do
    base = book(c, "Searchable")
    [book_id | _] = String.split(String.replace_prefix(base, "/api/v1/worksets/", ""), "/")
    {:ok, _legacy} = RintoPMO.LegacyDraftFixture.create(book_id, %{title: "期限 old"})
    first = create(c, base, "期限 A", "[visible](https://example.test/hidden_destination)")
    second = create(c, base, "期限 B", "20% or 20xx")
    archived = book(c, "Archived")
    _ = create(c, archived, "期限 archived", "archived")
    assert response(delete(c.conn, String.replace_suffix(archived, "/documents", "")), 204)

    query =
      "/api/v1/business-search?" <>
        URI.encode_query(q: "期限", sources: "draft_book_item", limit: 1)

    found = data(get(c.conn, query))

    assert %{
             "source_counts" => %{"draft_book_item" => 2},
             "total" => 2,
             "items" => [row],
             "next_cursor" => cursor
           } = found

    assert row["document_id"] == first["id"]
    next_url = query <> "&" <> URI.encode_query(cursor: cursor)

    assert %{"items" => [%{"document_id" => id}], "next_cursor" => nil} =
             data(get(c.conn, next_url))

    assert id == second["id"]

    assert data(patch(c.conn, base <> "/#{first["id"]}", %{base_version: 1, title: "期限 A new"}))[
             "version"
           ] == 2

    assert %{"error" => "search_changed"} = failed = c.conn |> get(next_url) |> json_response(409)
    refute Map.has_key?(failed, "data")

    assert %{"total" => 0} =
             data(
               get(c.conn, "/api/v1/business-search?q=hidden_destination&sources=draft_book_item")
             )

    assert %{"total" => 1} =
             data(get(c.conn, "/api/v1/business-search?q=20%25&sources=draft_book_item"))

    assert %{"error" => "validation_error"} =
             c.conn |> get("/api/v1/business-search?q=期限&sources=fact") |> json_response(422)
  end

  defp book(c, title) do
    b = data(post(c.conn, "/api/v1/worksets", %{title: title}), 201)
    "/api/v1/worksets/#{b["id"]}/documents"
  end

  defp create(c, base, title, markdown),
    do: data(post(c.conn, base, %{title: title, markdown: markdown}), 201)

  defp data(conn, status \\ 200), do: json_response(conn, status)["data"]
end
