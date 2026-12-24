defmodule RintoPMOWeb.V1.DraftBookBusinessTest do
  use RintoPMOWeb.ConnCase, async: true

  import Ecto.Query

  alias RintoPMO.Attachments.Storage
  alias RintoPMO.Cases.Case
  alias RintoPMO.Documents.{ChunkIndexState, Document, DocumentBlock, RevisionEvent}
  alias RintoPMO.Knowledge.{Facts, Habits, Manuscripts}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Repo
  alias RintoPMO.Reviews.DocumentRevision, as: BookRevision
  alias RintoPMO.Reviews.ReviewDocument
  alias RintoPMOWeb.MCP.{BusinessSearchTool, Servers}
  alias RintoPMOWeb.MCPHelpers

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

    assert %{"error" => "not_found"} =
             c.conn |> get(version <> "/annotations") |> json_response(404)

    unified =
      "/api/v1/documents/#{old["content_document_id"]}/revisions/#{old["document_revision_id"]}"

    assert data(get(c.conn, unified <> "/annotations")) == []

    annotation = %{
      "content" => "Discuss second group",
      "block_id" => block,
      "selection" => %{"start" => 7, "end" => 14, "quote" => "甲🙂"}
    }

    assert %{"error" => "validation_error"} =
             c.conn
             |> post(unified <> "/annotations", put_in(annotation, ["selection", "start"], 4))
             |> json_response(422)

    root = data(post(c.conn, unified <> "/annotations", annotation), 201)
    assert root["selected_text"] == "甲🙂" and root["revision_id"] == old["document_revision_id"]
    root_url = unified <> "/annotations/" <> root["id"]
    assert data(post(c.conn, root_url <> "/confirm", %{}))["confirmed_at"]

    assert %{"content" => "reply while confirmed"} =
             data(post(c.conn, root_url <> "/replies", %{content: "reply while confirmed"}), 201)

    assert data(delete(c.conn, root_url <> "/confirm"))["confirmed_at"] == nil

    assert %{"content" => "reply"} =
             data(post(c.conn, root_url <> "/replies", %{content: "reply"}), 201)

    updated = data(patch(c.conn, path, %{base_version: 1, title: "Only title"}))
    assert updated["version"] == 2
    refute Map.has_key?(updated, "content_document_id")
    refute Map.has_key?(updated, "document_revision_id")

    assert Enum.map(updated["blocks"], & &1["block_id"]) ==
             Enum.map(old["blocks"], & &1["block_id"])

    assert data(get(c.conn, version))["title"] == "Starter"

    for business_revision <- [old["revision_id"], updated["revision_id"]] do
      revision = Repo.get!(BookRevision, business_revision).document_revision_id
      assert Repo.exists?(from(i in ChunkIndexState, where: i.revision_id == ^revision))

      assert Repo.exists?(
               from(j in Oban.Job,
                 where: j.worker == "RintoPMO.Documents.ChunkIndexWorker",
                 where: fragment("? ->> 'revision_id' = ?", j.args, ^revision)
               )
             )
    end

    assert %{
             "revision_id" => revision,
             "creator_id" => author,
             "content_document_id" => paged_doc,
             "document_revision_id" => paged_rev
           } = data(get(c.conn, path <> "?page=content"))

    assert revision == updated["revision_id"] and author == c.current_actor.id
    assert paged_doc == old["content_document_id"]
    assert data(get(c.conn, version))["creator_id"] == author

    assert %{"error" => "not_found"} =
             c.conn
             |> get(
               "/api/v1/documents/#{paged_doc}/revisions/#{paged_rev}/annotations/#{root["id"]}"
             )
             |> json_response(404)

    assert %{"error" => "stale_review_document"} =
             c.conn |> patch(path, %{base_version: 1, title: "stale"}) |> json_response(409)

    assert %{"result" => "unchanged", "version" => 2} =
             data(patch(c.conn, path, %{base_version: 2, title: "Only title"}))
  end

  test "Case deletion fails closed when its backing document is also owned by a Draft Book", c do
    base = book(c, "Draft Book owner")
    item = create(c, base, "Private title", "Book text")
    book_path = base <> "/" <> item["id"]
    updated = data(patch(c.conn, book_path, %{base_version: 1, title: "New title"}))
    backing_id = Repo.get!(ReviewDocument, item["id"]).document_id

    assert %{"id" => id, "revision_id" => revision} =
             c.conn
             |> post("/api/v1/cases", %{
               request_id: UUIDv7.generate(),
               title: "Independent case",
               markdown: "Case text"
             })
             |> json_response(201)

    case_path = "/api/v1/cases/" <> id

    %{"impact_version" => impact} =
      c.conn |> get(case_path <> "/deletion-impact") |> json_response(200)

    # Independent ownership FKs accept this deliberate inconsistent fixture.
    record =
      Repo.get!(Case, id) |> Ecto.Changeset.change(document_id: backing_id) |> Repo.update!()

    for path <- [case_path, case_path <> "/deletion-impact"] do
      assert %{"error" => "case_content_unavailable"} = c.conn |> get(path) |> json_response(503)
    end

    assert %{"error" => "case_content_unavailable"} =
             c.conn
             |> patch(case_path, %{base_revision_id: revision, title: "Changed"})
             |> json_response(503)

    assert %{"error" => "case_content_unavailable"} =
             c.conn
             |> delete(case_path <> "?expected_impact=" <> impact)
             |> json_response(503)

    assert Repo.get!(Case, record.id) == record

    assert Repo.aggregate(from(e in RevisionEvent, where: e.document_id == ^backing_id), :count) ==
             2

    assert data(get(c.conn, book_path))["revision_id"] == updated["revision_id"]

    assert data(get(c.conn, book_path <> "/revisions/" <> item["revision_id"]))["title"] ==
             "Private title"
  end

  test "reference bytes are available only at the exact position that contains the attachment",
       c do
    file =
      insert(:attachment,
        actor: c.current_actor,
        provenance: :legacy_shared,
        width: nil,
        height: nil,
        checksum: nil
      )

    base = book(c, "book")
    item = create(c, base, "No attachments in body", "Body")
    loaded = data(get(c.conn, base <> "/#{item["id"]}"))

    unified =
      "/api/v1/documents/#{loaded["content_document_id"]}/revisions/#{loaded["document_revision_id"]}"

    root =
      data(
        post(c.conn, unified <> "/annotations", %{
          content: "[file](rinto://attachment/#{file.id})"
        }),
        201
      )

    assert %{"error" => "not_found"} =
             c.conn |> get(unified <> "/attachments/#{file.id}/content") |> json_response(404)

    Req.Test.stub(Storage, fn conn ->
      assert conn.method == "GET"
      Plug.Conn.send_resp(conn, 200, "synthetic bytes")
    end)

    stub_with(RintoPMO.AttachmentsMock, RintoPMO.Attachments)

    assert %{"error" => "attachment_in_use"} =
             c.conn |> delete("/api/v1/attachments/#{file.id}") |> json_response(409)

    response =
      get(
        c.conn,
        unified <> "/annotations/#{root["id"]}/attachments/#{file.id}/content"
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
             c.conn |> get("/api/v1/business-search?q=期限&sources=skill") |> json_response(422)
  end

  test "four sources select confirmed legacy and dedicated knowledge before counting and paging",
       c do
    base = book(c, "Synthetic")
    draft = create(c, base, "期限", "期限 also matches body")

    assert {:ok, requirement} =
             RintoPMO.Factory.create_requirement_fixture(%{
               title: "Requirement",
               description: "期限"
             })

    audit = %{actor_id: insert(:multica_agent).id, channel: "mcp"}

    {fact, a} =
      seed_knowledge(
        Facts,
        "fact_id",
        "期限",
        "[evidence](https://example.test/hidden-destination)",
        audit
      )

    grants = ~w(tool:habit-register)
    assert {:ok, credential, _} = MCPHelpers.issue(c.current_actor, audit.actor_id, grants)
    caller = {:mcp, audit.actor_id, credential.id, MapSet.new(grants)}

    assert {:ok, %{"id" => habit, "revision_id" => h}} =
             Manuscripts.register(caller, :habit, %{
               title: "期限",
               markdown: "Dedicated body",
               request_id: "dedicated"
             })

    assert {:ok, _} =
             Habits.confirm(
               %{id: habit, revision_id: h, expected_current_revision_id: nil},
               audit
             )

    assert {:ok, %{"pending_revision_id" => _}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{subject: "期限", statement: "Only pending", request_id: "unapproved"},
               audit
             )

    query = business_url("期限", "draft_book_item,requirement_body,fact,habit", 1)
    first = data(get(c.conn, query))
    assert first["total"] == 4

    assert first["source_counts"] == %{
             "draft_book_item" => 1,
             "requirement_body" => 1,
             "fact" => 1,
             "habit" => 1
           }

    assert [%{"source" => "draft_book_item", "document_id" => draft_id}] = first["items"]
    assert draft_id == draft["id"]

    second = search_next(c, query, first)
    assert [%{"source" => "requirement_body", "id" => requirement_id}] = second["items"]
    assert requirement_id == requirement.id
    third = search_next(c, query, second)
    assert [%{"source" => "fact", "id" => ^fact, "revision_id" => ^a} = hit] = third["items"]
    refute Map.has_key?(hit, "anchor")

    assert {:ok, %{"revision_id" => b}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{id: fact, base_revision_id: a, statement: "延期", request_id: "new"},
               audit
             )

    last = search_next(c, query, third)

    assert [
             %{
               "source" => "habit",
               "id" => ^habit,
               "revision_id" => ^h,
               "content_seq" => 1,
               "anchor" => %{"block_id" => _, "start" => 0, "end" => 6}
             }
           ] =
             last["items"]

    assert last["next_cursor"] == nil
    assert %{"total" => 2} = data(get(c.conn, business_url("期限", "requirement_body,fact", 1)))
    assert %{"total" => 0} = data(get(c.conn, business_url("延期", "fact", 1)))
    assert %{"total" => 0} = data(get(c.conn, business_url("hidden-destination", "fact", 1)))

    assert {:ok, _} =
             Facts.confirm(%{id: fact, revision_id: b, expected_current_revision_id: a}, audit)

    assert %{"total" => 1, "items" => [%{"revision_id" => ^b}]} =
             data(get(c.conn, business_url("延期", "fact", 1)))

    # The title still matches. The seen Fact version, not the count, changes.
    assert %{"error" => "search_changed"} =
             c.conn |> get(search_next_url(query, third)) |> json_response(409)

    assert %{"total" => 4} = data(get(c.conn, query))
    assert_mcp_four_source_pages(c, audit.actor_id)
  end

  defp assert_mcp_four_source_pages(c, actor_id) do
    keys = ~w(tool:business-search tool:draft_book-list resource_template:rinto://draft_book/{id}
              tool:draft_book-show_document tool:requirement_list resource_template:rinto://requirement/{id}
              tool:fact-list tool:fact-show tool:habit-list resource_template:rinto://habit/{id})
    {:ok, _, token} = MCPHelpers.issue(c.current_actor, actor_id, keys)
    auth = %{"authorization" => "Bearer " <> token}
    sources = ~w(draft_book_item requirement_body fact habit)
    args = %{"q" => "期限", "sources" => sources, "limit" => 1}

    seen =
      Enum.reduce(sources, nil, fn source, cursor ->
        args = if cursor, do: Map.put(args, "cursor", cursor), else: args

        assert {:ok,
                %{
                  total: 4,
                  applied_sources: ^sources,
                  items: [%{source: ^source}],
                  next_cursor: next
                }} =
                 MCPHelpers.call(Servers.All, "business-search", args, auth)

        if source != "habit", do: assert(is_binary(next))
        next
      end)

    assert seen == nil
  end

  test "MCP search intersects source grants before exact counts", c do
    agent = insert(:multica_agent)
    audit = %{actor_id: agent.id, channel: "mcp"}

    args = %{
      "q" => "期限",
      "sources" => ~w(draft_book_item requirement_body fact habit),
      "limit" => 1
    }

    key = "tool:business-search"
    allowed = ~w(tool:fact-list resource_template:rinto://fact/{id})
    _ = seed_knowledge(Facts, "fact_id", "期限", "first", audit)
    _ = seed_knowledge(Habits, "habit_id", "期限", "hidden", audit)

    assert {:ok, %{"fact_id" => hidden}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{subject: "期限", statement: "candidate", request_id: "hidden"},
               audit
             )

    refute is_nil(hidden)
    assert {:ok, only_search, _} = MCPHelpers.issue(c.current_actor, agent.id, [key])

    assert {:error, :forbidden} =
             BusinessSearchTool.search(
               {:mcp, agent.id, only_search.id, MapSet.new([key | allowed])},
               args
             )

    assert {:ok, grant, _} = MCPHelpers.issue(c.current_actor, agent.id, [key | allowed])

    assert {:error, :forbidden} =
             BusinessSearchTool.search({:mcp, agent.id, grant.id, MapSet.new(allowed)}, args)

    caller = {:mcp, agent.id, grant.id, MapSet.new([key | allowed])}

    assert {:ok,
            %{
              applied_sources: ["fact"],
              source_counts: %{"fact" => 1},
              total: 1,
              items: [%{source: "fact"}],
              next_cursor: nil
            }} = BusinessSearchTool.search(caller, args)

    assert {:error, :forbidden} =
             BusinessSearchTool.search(caller, %{args | "sources" => ["habit"]})

    assert {:error, :bad_request} =
             BusinessSearchTool.search(caller, %{args | "sources" => ["fact", "fact"]})
  end

  test "published MCP continuation tracks the authorized prefix, not pending candidates", c do
    audit = %{actor_id: insert(:multica_agent).id, channel: "mcp"}
    {first, a} = seed_knowledge(Facts, "fact_id", "期限", "Original", audit)

    assert {:ok, %{"fact_id" => second, "pending_revision_id" => next}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{subject: "期限", statement: "Second", request_id: "mcp-second"},
               audit
             )

    assert {:ok, _} =
             Facts.confirm(
               %{id: second, revision_id: next, expected_current_revision_id: nil},
               audit
             )

    keys = ~w(tool:business-search tool:fact-list tool:fact-show)
    {:ok, _, token} = MCPHelpers.issue(c.current_actor, audit.actor_id, keys)
    auth = %{"authorization" => "Bearer " <> token}
    rpc = fn args -> MCPHelpers.call(Servers.All, "business-search", args, auth) end
    args = %{"q" => "期限", "sources" => ["fact"], "limit" => 1}

    assert {:ok, %{total: 2, items: [%{id: ^first, revision_id: ^a}], next_cursor: cursor}} =
             rpc.(args)

    continuation = Map.put(args, "cursor", cursor)

    assert {:ok, %{"revision_id" => b}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{
                 id: first,
                 base_revision_id: a,
                 statement: "Replacement with the same title",
                 request_id: "mcp-pending"
               },
               audit
             )

    assert {:ok, %{total: 2, items: [%{id: ^second, revision_id: ^next}], next_cursor: nil}} =
             rpc.(continuation)

    url = business_url("期限", "fact", 1)
    rest = data(get(c.conn, url))

    assert MCPHelpers.refusal!(rpc.(Map.put(args, "cursor", rest["next_cursor"]))) =~
             "bad_request"

    assert %{"error" => "bad_request"} =
             c.conn |> get(search_next_url(url, %{"next_cursor" => cursor})) |> json_response(400)

    assert {:ok, _} =
             Facts.confirm(%{id: first, revision_id: b, expected_current_revision_id: a}, audit)

    broken = rpc.(continuation)
    assert MCPHelpers.refusal!(broken) =~ "search_changed"
    assert {:ok, %FastestMCP.Tools.Result{structured_content: nil}} = broken
    assert {:ok, %{total: 2, items: [%{id: ^first, revision_id: ^b}]}} = rpc.(args)
  end

  defp seed_knowledge(context, id_key, title, body, audit) do
    attrs = %{statement: body, request_id: "seed-#{id_key}"}
    attrs = if title == "", do: attrs, else: Map.put(attrs, :subject, title)

    assert {:ok, %{^id_key => id, "pending_revision_id" => rev}} =
             LegacyKnowledgeFixture.register(context, attrs, audit)

    assert {:ok, _} =
             context.confirm(
               %{id: id, revision_id: rev, expected_current_revision_id: nil},
               audit
             )

    {id, rev}
  end

  defp business_url(term, sources, limit),
    do: "/api/v1/business-search?" <> URI.encode_query(q: term, sources: sources, limit: limit)

  defp search_next(c, query, page), do: data(get(c.conn, search_next_url(query, page)))

  defp search_next_url(query, %{"next_cursor" => cursor}) when is_binary(cursor),
    do: query <> "&" <> URI.encode_query(cursor: cursor)

  test "a maximum-length keyword survives its cursor round trip and still detects same-count changes",
       c do
    keyword = String.duplicate("ab", 2_048)
    base = book(c, "Long keyword")
    first = create(c, base, "First", keyword)
    second = create(c, base, "Second", keyword <> "\n\nsuffix")

    path =
      "/api/v1/business-search?" <>
        URI.encode_query(q: keyword, sources: "draft_book_item", limit: 1)

    assert %{"items" => [%{"document_id" => first_id}], "total" => 2, "next_cursor" => cursor} =
             data(get(c.conn, path))

    assert first_id == first["id"]
    assert is_binary(cursor) and byte_size(cursor) <= 2048
    next = path <> "&" <> URI.encode_query(cursor: cursor)

    assert %{"items" => [%{"document_id" => second_id}], "total" => 2, "next_cursor" => nil} =
             data(get(c.conn, next))

    assert second_id == second["id"]

    assert %{"error" => "bad_request", "details" => %{"sources" => [_]}} =
             c.conn
             |> get("/api/v1/search?q=fixture&type=document&sources=draft_book_item")
             |> json_response(400)

    assert data(patch(c.conn, base <> "/#{first_id}", %{title: "Changed first", base_version: 1}))[
             "version"
           ] == 2

    assert %{"error" => "search_changed"} = c.conn |> get(next) |> json_response(409)
  end

  test "a broken dedicated revision fails closed on reads, search and saves without fallback",
       c do
    base = book(c, "Broken mapping fixture")
    item = create(c, base, "Searchable broken draft", "Body must not be returned")
    path = base <> "/" <> item["id"]
    snapshot = Repo.get!(BookRevision, item["revision_id"])

    assert {1, _} =
             Repo.delete_all(
               from(b in DocumentBlock,
                 where: b.revision_id == ^snapshot.document_revision_id and b.role == :title
               )
             )

    for url <- [
          path,
          path <> "?page=content",
          path <> "/revisions/" <> item["revision_id"],
          "/api/v1/business-search?q=searchable&sources=draft_book_item"
        ] do
      assert %{"error" => "content_integrity_error"} =
               error = c.conn |> get(url) |> json_response(500)

      refute Map.has_key?(error, "data")
    end

    assert %{"error" => "content_integrity_error"} =
             c.conn
             |> patch(path, %{base_version: 1, title: "Do not overwrite"})
             |> json_response(500)

    stored = Repo.get!(ReviewDocument, item["id"])
    assert stored.version == 1 and is_nil(stored.markdown) and is_nil(stored.title)

    assert Repo.aggregate(
             from(e in RevisionEvent, where: e.document_id == ^stored.document_id),
             :count
           ) == 1
  end

  defp book(c, title) do
    b = data(post(c.conn, "/api/v1/worksets", %{title: title}), 201)
    "/api/v1/worksets/#{b["id"]}/documents"
  end

  defp create(c, base, title, markdown),
    do: data(post(c.conn, base, %{title: title, markdown: markdown}), 201)

  defp data(conn, status \\ 200), do: json_response(conn, status)["data"]
end
