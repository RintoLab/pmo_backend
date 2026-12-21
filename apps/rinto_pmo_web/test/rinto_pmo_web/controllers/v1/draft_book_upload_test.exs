defmodule RintoPMOWeb.V1.DraftBookUploadTest do
  use RintoPMOWeb.ConnCase, async: false

  alias RintoPMO.Attachments.{Attachment, Key, Storage, Upload}
  alias RintoPMO.{DirectUploadFixture, LegacyDraftFixture, Repo, Reviews}
  alias RintoPMOWeb.MCPHelpers

  defmodule UnavailableStorage do
    def prepare_upload(_, _, _), do: {:error, {:unsupported_capability, :upload}}
  end

  setup do
    old = Application.get_env(:rinto_pmo, :attachment_direct_upload)
    Application.put_env(:rinto_pmo, :attachment_direct_upload, DirectUploadFixture)

    on_exit(fn ->
      if old,
        do: Application.put_env(:rinto_pmo, :attachment_direct_upload, old),
        else: Application.delete_env(:rinto_pmo, :attachment_direct_upload)
    end)

    {:ok, book} = Reviews.create_review(%{title: "DraftBook attachment"})
    %{book: book, path: ~p"/api/v1/worksets/#{book.id}"}
  end

  test "signs each permitted write target, with the owner, general purpose, and OpenAPI shape",
       c do
    item = draft(c.conn, c.path)
    exact = %{"document_id" => item["id"], "revision_id" => item["revision_id"]}
    root = root(c.conn, c.path, item)
    {input_schema, response_schema} = openapi()

    for target <- [
          %{},
          %{"document_id" => item["id"], "base_version" => 1},
          exact,
          Map.put(exact, "annotation_id", root["annotation_id"])
        ] do
      params = request(target)
      assert {:ok, _} = JSV.validate(params, input_schema)
      result = sign(c.conn, c.path, params)
      assert get_resp_header(result, "cache-control") == ["no-store"]
      assert %{"data" => grant} = response = json_response(result, 201)
      assert {:ok, _} = JSV.validate(response, response_schema)

      id = assert_staged(grant, c.current_actor.id)
      refute Repo.get(Attachment, id)
    end

    assert Repo.aggregate(Upload, :count) == 4
    refute Repo.exists?(Attachment)
  end

  test "refuses missing or MCP credentials and caller-supplied actor or chat purpose before granting",
       c do
    agent = insert(:multica_agent)

    {:ok, _, token} =
      MCPHelpers.issue(c.current_actor, agent.id, ["tool:attachment-prepare_upload"])

    mcp_conn = put_req_header(build_conn(), "authorization", "Bearer " <> token)

    for conn <- [build_conn(), mcp_conn] do
      result = sign(conn, c.path, request(%{}))
      assert get_resp_header(result, "cache-control") == ["no-store"]
      assert %{"error" => "unauthorized"} = json_response(result, 401)
    end

    for attrs <- [%{"actor_id" => agent.id}, %{"purpose" => "chat_image"}] do
      assert_error(c.conn, c.path, Map.merge(request(%{}), attrs), 422, "validation_error")
    end

    refute Repo.exists?(Upload)
  end

  test "rejects wrong parent, wrong revision and roots outside the exact revision without issuing",
       c do
    item = draft(c.conn, c.path)
    older_root = root(c.conn, c.path, item)
    older = exact_path(c.path, item)
    {:ok, second_book} = Reviews.create_review(%{title: "Other book"})
    second_path = ~p"/api/v1/worksets/#{second_book.id}"
    unrelated = draft(c.conn, second_path)
    unrelated_root = root(c.conn, second_path, unrelated)
    current = advance(c.conn, c.path, item)
    current_root = root(c.conn, c.path, current)

    exact = %{"document_id" => item["id"], "revision_id" => item["revision_id"]}

    for {path, target} <- [
          {second_path, %{"document_id" => item["id"], "base_version" => 2}},
          {second_path, exact},
          {c.path, Map.put(exact, "revision_id", unrelated["revision_id"])},
          {c.path, Map.put(exact, "annotation_id", unrelated_root["annotation_id"])},
          {c.path, Map.put(exact, "annotation_id", current_root["annotation_id"])}
        ],
        do: assert_error(c.conn, path, request(target), 404, "not_found")

    assert_error(
      c.conn,
      c.path,
      request(%{"document_id" => item["id"], "base_version" => 1}),
      409,
      "stale_review_document"
    )

    closed_path = older <> "/annotations/" <> older_root["annotation_id"] <> "/confirm"

    assert %{"data" => %{"confirmed_at" => confirmed}} =
             c.conn |> post(closed_path, %{}) |> json_response(200)

    assert is_binary(confirmed)
    reply = Map.put(exact, "annotation_id", older_root["annotation_id"])
    assert_error(c.conn, c.path, request(reply), 409, "draft_book_discussion_closed")
    refute Repo.exists?(Upload)
    # An extant historical revision is not a mismatch; its root composer is writable.
    assert %{"data" => _} = c.conn |> sign(c.path, request(exact)) |> json_response(201)
  end

  test "rejects all writes to archived books and does not route legacy edits via general binding",
       c do
    {:ok, legacy} = LegacyDraftFixture.create(c.book.id, %{title: "Legacy", markdown: "Old body"})
    {:ok, legacy_version} = Reviews.current_revision(c.book.id, legacy.id)
    edit = %{"document_id" => legacy.id, "base_version" => 1}
    note = %{"document_id" => legacy.id, "revision_id" => legacy_version.id}
    assert_error(c.conn, c.path, request(edit), 422, "draft_book_attachment_unsupported")
    assert_error(c.conn, c.path, request(note), 422, "draft_book_discussion_unsupported")

    item = draft(c.conn, c.path)
    root = root(c.conn, c.path, item)
    target = %{"document_id" => item["id"], "revision_id" => item["revision_id"]}
    assert {:ok, _} = Reviews.set_archived(c.book.id, true)

    for t <- [
          %{},
          %{"document_id" => item["id"], "base_version" => 1},
          target,
          Map.put(target, "annotation_id", root["annotation_id"])
        ] do
      assert_error(c.conn, c.path, request(t), 409, "review_archived")
    end

    refute Repo.exists?(Upload)
  end

  test "rejects malformed requests and rolls the staging row back on signing failure", c do
    assert_error(c.conn, ~p"/api/v1/worksets/not-a-book", request(%{}), 400, "bad_request")

    for params <- [
          %{},
          request(%{"revision_id" => UUIDv7.generate()}),
          request(%{"document_id" => "garbage", "base_version" => 1}),
          Map.put(request(%{}), "content_type", "bad\nvalue")
        ] do
      assert_error(c.conn, c.path, params, 422, "validation_error")
    end

    Application.put_env(:rinto_pmo, :attachment_direct_upload, UnavailableStorage)
    assert_error(c.conn, c.path, request(%{}), 503, "storage_unavailable")
    refute Repo.exists?(Upload)
  end

  test "a staging grant does not authorize saving after the book has been archived", c do
    grant = sign(c.conn, c.path, request(%{})) |> json_response(201) |> Map.fetch!("data")
    id = assert_staged(grant, c.current_actor.id)
    assert {:ok, _} = Reviews.set_archived(c.book.id, true)

    assert %{"error" => "review_archived"} =
             c.conn
             |> post(c.path <> "/documents", %{title: "Draft", markdown: attachment_link(grant)})
             |> json_response(409)

    assert Repo.get!(Upload, id).purpose == :general
    refute Repo.get(Attachment, id)
    assert Reviews.list_documents(c.book.id) == []
  end

  test "actual body and reply writes bind the staged file; only its exact position can download it",
       c do
    stub_with(RintoPMO.AttachmentsMock, RintoPMO.Attachments)
    grant = sign(c.conn, c.path, request(%{})) |> json_response(201) |> Map.fetch!("data")
    id = assert_staged(grant, c.current_actor.id)
    assert is_nil(Repo.get(Attachment, id))
    stub_stored_object(grant["res_key"])
    item = draft(c.conn, c.path, attachment_link(grant))
    path = exact_path(c.path, item)
    assert_download(c.conn, path, grant, id)

    root = root(c.conn, c.path, item)

    target = %{
      "document_id" => item["id"],
      "revision_id" => item["revision_id"],
      "annotation_id" => root["annotation_id"]
    }

    grant = sign(c.conn, c.path, request(target)) |> json_response(201) |> Map.fetch!("data")
    id = assert_staged(grant, c.current_actor.id)
    stub_stored_object(grant["res_key"])
    thread = path <> "/annotations/" <> root["annotation_id"]

    assert %{"data" => %{"reply_id" => reply}} =
             c.conn
             |> post(thread <> "/replies", %{content: attachment_link(grant)})
             |> json_response(201)

    assert_download(c.conn, thread <> "/replies/" <> reply, grant, id)

    for wrong <- [path, thread],
        do: assert(response(get(c.conn, content_path(wrong, grant)), 404))
  end

  test "Case cannot bind a Draft Book attachment or remove its exact reference", c do
    stub_with(RintoPMO.AttachmentsMock, RintoPMO.Attachments)
    grant = sign(c.conn, c.path, request(%{})) |> json_response(201) |> Map.fetch!("data")
    id = assert_staged(grant, c.current_actor.id)
    stub_stored_object(grant["res_key"])
    item = draft(c.conn, c.path, attachment_link(grant))

    registration = %{
      request_id: UUIDv7.generate(),
      title: "Independent case",
      markdown: "Plain body"
    }

    assert %{"error" => "unresolvable_references"} =
             c.conn
             |> post("/api/v1/cases", %{registration | markdown: attachment_link(grant)})
             |> json_response(422)

    assert %{"id" => case_id, "revision_id" => revision} =
             c.conn |> post("/api/v1/cases", registration) |> json_response(201)

    case_path = "/api/v1/cases/" <> case_id

    assert %{"blocks" => [%{"block_id" => block}]} =
             c.conn |> get(case_path <> "?scope=content") |> json_response(200)

    assert %{"error" => "unresolvable_references"} =
             c.conn
             |> patch(case_path, %{
               base_revision_id: revision,
               block_ops: [%{op: "update", block_id: block, content: attachment_link(grant)}]
             })
             |> json_response(422)

    assert %{"impact_version" => impact, "revision_id" => ^revision, "revision_count" => 1} =
             c.conn |> get(case_path <> "/deletion-impact") |> json_response(200)

    assert c.conn |> delete(case_path <> "?expected_impact=" <> impact) |> response(204) == ""
    assert_download(c.conn, exact_path(c.path, item), grant, id)
  end

  defp request(target),
    do: %{"target" => target, "content_type" => "text/plain", "filename" => "test.txt"}

  defp sign(conn, path, body), do: post(conn, path <> "/attachments/uploads", body)

  defp assert_error(conn, path, params, status, code) do
    assert %{"error" => ^code} = error = conn |> sign(path, params) |> json_response(status)
    refute Map.has_key?(error, "data")
  end

  defp assert_staged(grant, actor) do
    assert %{
             "res_key" => key,
             "uri" => uri,
             "upload_expires_at" => upload,
             "bind_expires_at" => bind
           } = grant

    assert uri == "rinto://attachment/" <> key

    assert %{"method" => "POST", "fields" => %{"key" => staging, "Content-Type" => "text/plain"}} =
             grant["upload"]

    assert staging == "attachment-uploads/" <> key
    assert {:ok, upload_until, 0} = DateTime.from_iso8601(upload)
    assert {:ok, bind_until, 0} = DateTime.from_iso8601(bind)
    assert DateTime.compare(bind_until, upload_until) == :gt
    id = Key.id(key)

    assert %{actor_id: ^actor, purpose: :general, bind_expires_at: ^bind_until} =
             Repo.get!(Upload, id)

    id
  end

  defp draft(conn, path, markdown \\ "Body") do
    assert %{"data" => item} =
             conn
             |> post(path <> "/documents", %{title: "Draft", markdown: markdown})
             |> json_response(201)

    item
  end

  defp advance(conn, path, item) do
    assert %{"data" => updated} =
             conn
             |> patch(path <> "/documents/" <> item["id"], %{base_version: 1, title: "New"})
             |> json_response(200)

    updated
  end

  defp root(conn, path, item) do
    assert %{"data" => root} =
             conn
             |> post(exact_path(path, item) <> "/annotations", %{content: "Thread"})
             |> json_response(201)

    root
  end

  defp exact_path(path, item),
    do: path <> "/documents/" <> item["id"] <> "/revisions/" <> item["revision_id"]

  defp content_path(position, grant),
    do: position <> "/attachments/" <> grant["res_key"] <> "/content"

  defp attachment_link(grant), do: "[test](#{grant["uri"]})"

  defp assert_download(conn, position, grant, id) do
    assert %{is_dedicated: true} = Repo.get!(Attachment, id)
    refute Repo.get(Upload, id)
    assert_error_sent(404, fn -> get(conn, "/api/v1/attachments/" <> id) end)
    assert response(get(build_conn(), content_path(position, grant)), 401)
    assert response(get(conn, content_path(position, grant)), 200) == "bytes"
  end

  defp stub_stored_object(key) do
    Req.Test.stub(Storage, fn conn ->
      assert List.last(conn.path_info) == key

      case {conn.method, Enum.at(conn.path_info, -2)} do
        {"HEAD", "attachment-uploads"} -> object_headers(conn, "text/plain")
        {"PUT", "attachments"} -> send_resp(conn, 200, "")
        {"HEAD", "attachments"} -> object_headers(conn, "application/octet-stream")
        {"GET", "attachments"} -> send_resp(conn, 200, "bytes")
      end
    end)
  end

  defp object_headers(conn, type) do
    conn
    |> put_resp_header("etag", "fixture")
    |> put_resp_header("x-fixture-source", "fixture")
    |> put_resp_header("content-length", "5")
    |> put_resp_header("content-type", type)
    |> send_resp(200, "")
  end

  defp openapi do
    path = Path.expand("../../../../../../openapi.yaml", __DIR__)

    [doc] =
      :yamerl_constr.file(String.to_charlist(path), [:str_node_as_binary, map_node_format: :map])

    spec = doc["paths"]["/worksets/{id}/attachments/uploads"]["post"]
    assert spec["security"] == [%{"ActorToken" => []}]
    input = spec["requestBody"]["content"]["application/json"]["schema"]
    output = spec["responses"]["201"]["content"]["application/json"]["schema"]
    schemas = %{"components" => doc["components"]}
    {JSV.build!(Map.merge(schemas, input)), JSV.build!(Map.merge(schemas, output))}
  end
end
