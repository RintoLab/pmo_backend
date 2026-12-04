defmodule RintoPMOWeb.V1.ReferenceControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.References.Resolver
  alias RintoPMO.References.ResolverMock
  alias RintoPMO.Reviews

  defp resolved(fields) do
    Map.merge(
      %{
        uri: "rinto://task/x",
        type: "task",
        state: :ok,
        title: nil,
        subtitle: nil,
        excerpt: nil,
        document_id: nil,
        document_title: nil,
        project_slug: nil,
        archived: false
      },
      fields
    )
  end

  test "the public stable path is no longer a Phoenix controller route" do
    assert :error =
             Phoenix.Router.route_info(
               RintoPMOWeb.Router,
               "GET",
               "/r/requirement/#{UUIDv7.generate()}",
               "www.example.com"
             )
  end

  test "GET target does not expose paths to missing or invalid Bearer credentials" do
    %{id: id} = insert(:requirement)
    path = ~p"/api/v1/references/target/requirement/#{id}"

    for conn <- [
          build_conn(),
          put_req_header(build_conn(), "authorization", "Bearer wrong-token")
        ] do
      assert_no_target(get(conn, path), 401, "unauthorized")
    end
  end

  test "GET target cannot be overridden by query parameters and refuses unsupported IDs", %{
    conn: conn
  } do
    %{id: id} = insert(:requirement)
    valid_path = ~p"/api/v1/references/target/requirement/#{id}"

    for path <- [
          valid_path <> "?type=document&id=#{id}",
          valid_path <> "?target_path=https://elsewhere.test",
          ~p"/api/v1/references/target/attachment/#{id}",
          ~p"/api/v1/references/target/requirement/not-an-id"
        ] do
      assert_no_target(get(conn, path), 404, "not_found")
    end
  end

  test "POST resolve answers one entry per URI", %{conn: conn} do
    uris = ["rinto://task/a", "rinto://intel/b"]

    expect(ResolverMock, :resolve, fn ^uris ->
      {:ok,
       [
         resolved(%{uri: "rinto://task/a", title: "接入 r-nacos", subtitle: "open"}),
         resolved(%{uri: "rinto://intel/b", type: "intel", state: :unknown_type})
       ]}
    end)

    conn = post(conn, ~p"/api/v1/references/resolve", %{uris: uris})

    assert [first, second] = json_response(conn, 200)["data"]
    assert first["uri"] == "rinto://task/a"
    assert first["state"] == "ok"
    assert first["title"] == "接入 r-nacos"
    assert second["state"] == "unknown_type"
  end

  test "POST resolve returns a stable requirement URL and preserves the batch positions", %{
    conn: conn
  } do
    requirement = insert(:requirement, title: "登录")
    uri = "rinto://requirement/#{requirement.id}"
    expect(ResolverMock, :resolve, &Resolver.resolve/1)

    conn = post(conn, ~p"/api/v1/references/resolve", %{uris: [uri, "invalid", uri]})
    assert [data, %{"state" => "invalid"}, repeated] = json_response(conn, 200)["data"]
    assert data == repeated
    assert data["id"] == requirement.id
    assert data["type"] == "requirement"
    assert data["project_slug"] == nil
    assert data["web_url"] == "https://pmo.example.test:8443/r/requirement/#{requirement.id}"
  end

  test "POST resolve reads worksets through the real resolver", %{conn: conn} do
    {:ok, workset} = Reviews.create_review(%{title: "调查", description: "对照方案"})
    {:ok, _} = Reviews.set_archived(workset.id, true)
    target = "rinto://draft_book/#{workset.id}"
    missing = "rinto://draft_book/#{UUIDv7.generate()}"
    expect(ResolverMock, :resolve, &Resolver.resolve/1)

    assert %{"data" => [active, absent, invalid]} =
             conn
             |> post(~p"/api/v1/references/resolve", %{
               uris: [target, missing, "rinto://draft_book/not-an-id"]
             })
             |> json_response(200)

    assert %{
             "uri" => ^target,
             "type" => "draft_book",
             "state" => "ok",
             "title" => "调查",
             "excerpt" => "对照方案",
             "archived" => true
           } = active

    assert absent["state"] == "broken"
    assert invalid["state"] == "invalid"
  end

  test "POST resolve carries the document a block sits in", %{conn: conn} do
    document_id = UUIDv7.generate()

    expect(ResolverMock, :resolve, fn _uris ->
      {:ok,
       [
         resolved(%{
           uri: "rinto://block/a",
           type: "block",
           title: "部署步骤",
           document_id: document_id,
           document_title: "上线流程"
         })
       ]}
    end)

    conn = post(conn, ~p"/api/v1/references/resolve", %{uris: ["rinto://block/a"]})

    assert [data] = json_response(conn, 200)["data"]
    assert data["document_id"] == document_id
    assert data["document_title"] == "上线流程"
  end

  # Choosing `rinto://` over `/documents/{id}` was a refusal to bind stored
  # bodies to the web application's routes. Handing routes back here would put
  # that coupling in by the other door.
  test "POST resolve returns no URLs", %{conn: conn} do
    expect(ResolverMock, :resolve, fn _uris -> {:ok, [resolved(%{title: "甲"})]} end)

    conn = post(conn, ~p"/api/v1/references/resolve", %{uris: ["rinto://task/a"]})

    assert [data] = json_response(conn, 200)["data"]
    assert Map.keys(data) |> Enum.all?(&(&1 not in ["url", "path", "href", "link"]))
  end

  test "POST resolve refuses a batch over the ceiling", %{conn: conn} do
    expect(ResolverMock, :resolve, fn _uris ->
      {:error, :too_many_references, %{max: 200, given: 201}}
    end)

    conn = post(conn, ~p"/api/v1/references/resolve", %{uris: ["rinto://task/a"]})

    assert %{"error" => "too_many_references", "details" => %{"max" => 200}} =
             json_response(conn, 422)
  end

  test "POST resolve rejects a missing or malformed uris list", %{conn: conn} do
    assert %{"error" => "bad_request"} =
             conn |> post(~p"/api/v1/references/resolve", %{}) |> json_response(400)

    assert %{"error" => "bad_request"} =
             conn
             |> post(~p"/api/v1/references/resolve", %{uris: "rinto://task/a"})
             |> json_response(400)

    assert %{"error" => "bad_request"} =
             conn |> post(~p"/api/v1/references/resolve", %{uris: [1, 2]}) |> json_response(400)
  end

  test "POST resolve accepts an empty list", %{conn: conn} do
    expect(ResolverMock, :resolve, fn [] -> {:ok, []} end)

    conn = post(conn, ~p"/api/v1/references/resolve", %{uris: []})

    assert json_response(conn, 200)["data"] == []
  end

  defp assert_no_target(conn, status, error) do
    assert %{"error" => ^error} = payload = json_response(conn, status)
    refute Map.has_key?(payload, "target_path")
    assert get_resp_header(conn, "location") == []
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end
end
