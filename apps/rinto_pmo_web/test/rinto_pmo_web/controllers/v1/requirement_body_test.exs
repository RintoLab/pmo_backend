defmodule RintoPMOWeb.V1.RequirementBodyTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import Ecto.Query
  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.{Actors, Repo, Reviews}
  alias RintoPMO.Documents.{Document, DocumentRevision, RevisionEvent}
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Reviews.DraftBook
  alias RintoPMOWeb.MCP.FixtureServer

  @template "resource_template:rinto://requirement/{id}"

  test "requirement body revisions do not change lifecycle, priority-only writes do not change versions, and stale mixed edits change nothing" do
    first = create_body(%{title: "Original", description: "甲🙂通过，乙🙂通过"})
    path = path(first["id"])
    r1 = first["body_revision_id"]

    assert [%{"role" => "title", "position" => 0, "block_id" => title_block} | _] =
             first["blocks"]

    assert first["stage"] == nil and first["documents"] == []

    second = patch_body(path, %{title: "Renamed", base_body_revision_id: r1})
    assert [%{"block_id" => ^title_block} | _] = second["blocks"]
    assert second["body_revision_id"] != r1
    assert second["status_sequence"] == 1
    assert patch_body(path, %{priority: 2})["body_revision_id"] == second["body_revision_id"]

    assert %{"error" => "stale_requirement_body"} =
             web()
             |> patch(path, %{description: "Loser", priority: 5, base_body_revision_id: r1})
             |> json_response(409)

    assert %{"data" => %{"priority" => 2, "description" => "甲🙂通过，乙🙂通过"}} =
             web() |> get(path) |> json_response(200)

    r2 = second["body_revision_id"]

    assert %{
             "data" => [
               %{"body_revision_id" => ^r2, "parent_body_revision_id" => ^r1},
               %{"body_revision_id" => ^r1, "parent_body_revision_id" => nil}
             ]
           } =
             web() |> get(path <> "/body/revisions") |> json_response(200)

    assert %{"data" => %{"parent_body_revision_id" => ^r1}} =
             web() |> get(path <> "/body/revisions/" <> r2) |> json_response(200)

    d = Repo.get!(Requirement, first["id"]).document_id
    assert_raise Ecto.NoResultsError, fn -> RintoPMO.Documents.get_document!(d) end

    assert %{"data" => [%{"title" => "Renamed"}]} =
             web() |> get("/api/v1/requirements?name=Renamed&limit=1") |> json_response(200)

    assert %{"data" => []} =
             web() |> get("/api/v1/requirements?name=Original") |> json_response(200)
  end

  test "rejects legacy expected_legacy_body and enforces base_body_revision_id on dedicated edits",
       c do
    req = create_body(%{title: "Dedicated", description: "raw\r\n "})
    id = req["id"]
    rev = req["body_revision_id"]

    legacy_args = %{
      "id" => id,
      "title" => "After",
      "expected_legacy_body" => %{"title" => "Dedicated", "description" => "raw\r\n "}
    }

    args = %{"id" => id, "title" => "After", "base_body_revision_id" => rev}
    read_only = input(c, [@template])
    write_and_read = input(c, ["tool:requirement_update", @template])

    assert {:error, %FastestMCP.Error{code: :invalid_params}} =
             call(FixtureServer, "requirement-update", legacy_args, write_and_read)

    assert %{"error" => "validation_error"} =
             web() |> patch(path(id), legacy_args) |> json_response(422)

    assert {:error, %FastestMCP.Error{}} =
             call(FixtureServer, "requirement-update", args, read_only)

    assert %{"error" => "validation_error"} =
             web() |> patch(path(id), %{description: "missing base"}) |> json_response(422)

    stale = Map.put(args, "base_body_revision_id", UUIDv7.generate())

    assert refusal!(call(FixtureServer, "requirement-update", stale, write_and_read)) =~
             "stale_requirement_body"

    assert {:ok, %{"id" => ^id, "result" => "updated", "body_revision_id" => next_rev}} =
             call(FixtureServer, "requirement-update", args, write_and_read)

    assert is_binary(next_rev) and next_rev != rev

    assert %{"data" => revisions} =
             web() |> get(path(id) <> "/body/revisions") |> json_response(200)

    assert length(revisions) == 2
  end

  test "template-only readers can finish UTF-8 current pages, not history, and lose the old chain on a change",
       c do
    text = String.duplicate("甲🙂abc\r\n", 2_600)
    req = create_body(%{title: "Long current body", description: text})
    id = req["id"]
    base = "rinto://requirement/#{id}"
    auth = input(c, [@template])

    assert {:error, %FastestMCP.Error{code: :invalid_params}} = resource(auth, base)
    assert {:ok, first} = resource(auth, base <> "?page=content")
    cursor = first["next_cursor"]
    assert is_binary(cursor)
    pages = [first | remaining(auth, base, cursor)]
    assert Enum.all?(pages, &(&1["body_revision_id"] == req["body_revision_id"]))

    actual =
      pages
      |> Enum.flat_map(& &1["fragments"])
      |> Enum.filter(&(&1["role"] == "body"))
      |> Enum.map_join(& &1["text"])

    assert actual == text

    assert {:error, %FastestMCP.Error{}} =
             call(FixtureServer, "requirement-list_revisions", %{"id" => id}, auth)

    patch_body(path(id), %{title: "Changed", base_body_revision_id: req["body_revision_id"]})

    assert {:error,
            %FastestMCP.Error{code: :invalid_params, details: %{code: "content_read_changed"}}} =
             resource(auth, next_uri(base, cursor))
  end

  test "attachment independent exact discussions cannot read another version's roots" do
    req = create_body(%{title: "Discussion", description: "甲🙂通过，乙🙂通过"})
    r1 = req["body_revision_id"]
    assert [_, %{"block_id" => block}] = req["blocks"]

    %{"data" => %{"content_document_id" => doc_id, "document_revision_id" => ^r1}} =
      web() |> get(path(req["id"])) |> json_response(200)

    legacy_notes = path(req["id"]) <> "/body/revisions/" <> r1 <> "/annotations"
    assert %{"error" => "not_found"} = web() |> get(legacy_notes) |> json_response(404)

    version = "/api/v1/documents/#{doc_id}/revisions/"
    notes = version <> r1 <> "/annotations"

    assert %{"data" => %{"id" => root, "revision_id" => ^r1}} =
             web()
             |> post(notes, %{
               content: "Second occurrence",
               block_id: block,
               selection: %{start: 23, end: 29, quote: "通过"}
             })
             |> json_response(201)

    r2 =
      patch_body(path(req["id"]), %{title: "Discussion revised", base_body_revision_id: r1})[
        "body_revision_id"
      ]

    assert json_response(get(web(), version <> r2 <> "/annotations/" <> root), 404)

    assert %{"data" => %{"annotation_id" => ^root}} =
             web()
             |> post(notes <> "/" <> root <> "/replies", %{content: "Reply to this exact version"})
             |> json_response(201)
  end

  test "two sources share one page and an equal-count change to an earlier result invalidates continuation",
       c do
    {:ok, book} = Reviews.create_review(%{title: "Synthetic book"})
    caller = {:web, c.human_actor.id, Actors.actor_token_generation()}

    {:ok, item} =
      DraftBook.create(caller, book.id, %{title: "期限 book", markdown: "期限 once again"})

    req = create_body(%{title: "Requirement", description: "期限 body"})
    ignored = insert(:requirement, title: "期限 archived", status: :cancelled)
    {:ok, _} = RintoPMO.Requirements.archive_requirement(ignored)

    query =
      "/api/v1/business-search?" <>
        URI.encode_query(q: "期限", limit: 1, sources: "draft_book_item,requirement_body")

    assert %{
             "data" => %{
               "total" => 2,
               "source_counts" => %{"draft_book_item" => 1, "requirement_body" => 1},
               "items" => [%{"source" => "draft_book_item"}],
               "next_cursor" => cursor
             }
           } =
             web() |> get(query) |> json_response(200)

    next = query <> "&" <> URI.encode_query(cursor: cursor)

    assert %{
             "data" => %{
               "items" => [%{"source" => "requirement_body", "id" => id}],
               "next_cursor" => nil
             }
           } =
             web() |> get(next) |> json_response(200)

    assert id == req["id"]

    assert {:ok, _} =
             DraftBook.update(caller, book.id, item.id, %{
               base_version: item.version,
               title: "期限 updated"
             })

    assert %{"error" => "search_changed"} = error = web() |> get(next) |> json_response(409)
    refute Map.has_key?(error, "data")
  end

  test "fresh pre-response verification sees a returned-prefix change after the second page was scanned",
       c do
    {:ok, book} = Reviews.create_review(%{title: "Synthetic book"})
    caller = {:web, c.human_actor.id, Actors.actor_token_generation()}
    {:ok, item} = DraftBook.create(caller, book.id, %{title: "期限 first", markdown: ""})
    create_body(%{title: "期限 second"})
    sources = RintoPMO.BusinessKeywordSearch.sources()
    search = RintoPMO.BusinessKeywordSearch
    assert {:ok, {%{total: 2}, previous, _}} = search.page("期限", sources, 1, nil)

    assert {:ok, {%{total: 2, items: [%{source: "requirement_body"}]}, nil, candidate_seal}} =
             search.page("期限", sources, 1, previous)

    assert search.same_candidates?(sources, candidate_seal)

    assert {:ok, _} =
             DraftBook.update(caller, book.id, item.id, %{
               base_version: item.version,
               title: "期限 replacement"
             })

    refute search.same_candidates?(sources, candidate_seal)
    assert {:error, :search_changed} = search.page("期限", sources, 1, previous)
  end

  test "MCP writes return only the command version, without leaking present or subsequent body text",
       c do
    access = input(c, ["tool:requirement_create", "tool:requirement_update", @template])

    assert {:ok, %{"id" => id, "body_revision_id" => r1} = created} =
             call(
               FixtureServer,
               "requirement-create",
               %{"title" => "Receipt", "description" => "Private text"},
               access
             )

    assert Enum.sort(Map.keys(created)) ==
             ~w(body_revision_id content_document_id id parent_id result)

    assert {:ok, %{"id" => ^id, "body_revision_id" => r2, "result" => "updated"} = receipt} =
             call(
               FixtureServer,
               "requirement-update",
               %{"id" => id, "title" => "First edit", "base_body_revision_id" => r1},
               access
             )

    r3 =
      patch_body(path(id), %{description: "A later edit", base_body_revision_id: r2})[
        "body_revision_id"
      ]

    refute r2 == r3
    assert Enum.sort(Map.keys(receipt)) == ~w(body_revision_id content_document_id id result)
    assert receipt["content_document_id"] == created["content_document_id"]
  end

  test "partial MCP writes reject invalid inherited references without returning their details",
       c do
    doc = insert(:document)
    published = insert(:document_revision, document: doc)
    block = insert(:document_block, revision: published)
    uri = "rinto://block/#{block.block_id}"

    body =
      create_body(%{title: "Keep private description", description: "[See reference](#{uri})"})

    insert_revision_after(published, document: doc)
    at_start = persistence_counts()

    result =
      mcp_wire(input(c, ["tool:requirement_update"]), "requirement-update", %{
        id: body["id"],
        base_body_revision_id: body["body_revision_id"],
        title: "Proposed title",
        priority: 1
      })

    assert %{"isError" => true, "content" => [%{"text" => message}]} = result
    assert message =~ "422 (unresolvable_references)"
    refute JSON.encode!(result["content"]) =~ uri
    refute JSON.encode!(result["content"]) =~ block.block_id
    refute JSON.encode!(Map.get(result, "structuredContent")) =~ uri
    refute JSON.encode!(Map.get(result, "structuredContent")) =~ block.block_id

    assert persistence_counts() == at_start
    assert current_body_view(body["id"]) == body_view(body)
  end

  test "invalid dedicated titles are field validation failures with no side effects", c do
    body = create_body(%{title: "Original title", description: "Still here"})
    at_start = persistence_counts()
    invalid = %{title: "First line\nSecond line", priority: 1}
    edit = Map.put(invalid, :base_body_revision_id, body["body_revision_id"])

    assert %{"error" => "validation_error", "details" => %{"title" => [_]}} =
             web() |> post("/api/v1/requirements", invalid) |> json_response(422)

    assert %{"error" => "validation_error", "details" => %{"title" => [_]}} =
             web() |> patch(path(body["id"]), edit) |> json_response(422)

    assert %{"isError" => true, "content" => [%{"text" => create_error}]} =
             mcp_wire(input(c, ["tool:requirement_create"]), "requirement-create", invalid)

    assert %{"isError" => true, "content" => [%{"text" => update_error}]} =
             mcp_wire(
               input(c, ["tool:requirement_update"]),
               "requirement-update",
               Map.put(edit, :id, body["id"])
             )

    for error <- [create_error, update_error] do
      assert error =~ "422 (validation_error)"
      assert error =~ "title: must be single-line"
    end

    assert persistence_counts() == at_start
    assert current_body_view(body["id"]) == body_view(body)
  end

  defp current_body_view(id),
    do: web() |> get(path(id)) |> json_response(200) |> Map.fetch!("data") |> body_view()

  defp body_view(data),
    do: Map.take(data, ~w(title description body_revision_id priority status_sequence updated_at))

  defp persistence_counts do
    Enum.map(
      [Requirement, Document, DocumentRevision, RevisionEvent, Receipt, Oban.Job],
      fn schema ->
        Repo.aggregate(from(row in schema), :count)
      end
    )
  end

  defp mcp_wire(%{"authorization" => auth}, name, args) do
    version = "2026-07-28"

    params = %{
      name: name,
      arguments: args,
      _meta: %{
        "io.modelcontextprotocol/protocolVersion" => version,
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }
    }

    build_conn()
    |> put_req_header("authorization", auth)
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("mcp-protocol-version", version)
    |> put_req_header("mcp-method", "tools/call")
    |> put_req_header("mcp-name", name)
    |> post("/mcp", JSON.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/call", params: params}))
    |> json_response(200)
    |> Map.fetch!("result")
  end

  defp web, do: authenticate(build_conn())
  defp path(id), do: "/api/v1/requirements/" <> id

  defp create_body(input),
    do: web() |> post("/api/v1/requirements", input) |> json_response(201) |> Map.fetch!("data")

  defp patch_body(path, input),
    do: web() |> patch(path, input) |> json_response(200) |> Map.fetch!("data")

  defp input(c, keys) do
    {:ok, _, token} = issue(c.human_actor, c.current_actor.id, keys)
    %{"authorization" => "Bearer " <> token}
  end

  defp resource(auth, uri) do
    case FastestMCP.read_resource(FixtureServer, uri, auth_input: auth) do
      {:ok, %{contents: [%{content: payload}]}} -> {:ok, JSON.decode!(payload)}
      error -> error
    end
  end

  defp next_uri(base, cursor),
    do: base <> "?" <> URI.encode_query(page: "content", cursor: cursor)

  defp remaining(_, _, nil), do: []

  defp remaining(auth, base, cursor) do
    assert {:ok, page} = resource(auth, next_uri(base, cursor))
    [page | remaining(auth, base, page["next_cursor"])]
  end
end
