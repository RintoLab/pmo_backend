defmodule RintoPMOWeb.V1.ChatControllerTest do
  use RintoPMOWeb.ConnCase, async: false

  alias RintoPMO.{Documents, Repo}
  alias RintoPMO.Documents.{ChangeCache, ChangeSnapshot, WorkingCopies}
  alias RintoPMO.MulticaChat.Client

  @id "018cccc4-7abf-7000-8000-000000000031"
  @agent "018cccc4-7abf-7000-8000-000000000032"
  @page "018cccc4-7abf-7000-8000-000000000033"
  @submission "018cccc4-7abf-7000-8000-000000000034"
  @token "mul_fake_server_token"

  setup {Req.Test, :verify_on_exit!}

  setup do
    old = Application.get_env(:rinto_pmo, Client)

    Application.put_env(:rinto_pmo, Client,
      origin: "https://multica.example.test",
      token: @token,
      workspace_id: @id,
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      if old,
        do: Application.put_env(:rinto_pmo, Client, old),
        else: Application.delete_env(:rinto_pmo, Client)
    end)
  end

  test "agent list is served from PostgreSQL and does not call the upstream", %{conn: conn} do
    insert(:actor, kind: :ai, default: true)

    insert(:multica_agent,
      id: @agent,
      name: "A Current",
      avatar_url: "https://example.test/avatar.png"
    )

    archived =
      insert(:multica_agent, name: "B Archived", enabled: false, archived_at: DateTime.utc_now())

    archived_id = archived.id

    assert %{
             "data" => [
               %{
                 "id" => @agent,
                 "kind" => "agent",
                 "source" => "multica",
                 "avatar_url" => "https://example.test/avatar.png",
                 "archived_at" => nil
               },
               %{"id" => ^archived_id, "archived_at" => archived_at}
             ]
           } = conn |> get(~p"/api/v1/chat/agents") |> json_response(200)

    assert {:ok, _, 0} = DateTime.from_iso8601(archived_at)
  end

  test "returns the canonical session before sending and preserves the page link on that session",
       %{conn: conn} do
    Req.Test.expect(__MODULE__, fn upstream ->
      assert upstream.request_path == "/api/chat/sessions"
      assert get_req_header(upstream, "authorization") == ["Bearer #{@token}"]
      assert decoded_body(upstream) == %{"agent_id" => @agent}

      upstream
      |> put_status(201)
      |> Req.Test.json(%{"id" => @id, "agent_id" => @agent, "status" => "active"})
    end)

    assert %{"data" => %{"id" => id}} =
             conn |> post(~p"/api/v1/chat/sessions", %{agent_id: @agent}) |> json_response(201)

    assert id == @id

    Req.Test.expect(__MODULE__, fn upstream ->
      assert upstream.request_path == "/api/chat/sessions/#{id}/messages"

      assert decoded_body(upstream) == %{
               "content" => "Review [this page](rinto://document/#{@page})",
               "submission_id" => @submission
             }

      upstream |> put_status(201) |> Req.Test.json(%{"message_id" => @page, "task_id" => @agent})
    end)

    assert %{"data" => %{"message_id" => @page, "task_id" => @agent}} =
             conn
             |> post(~p"/api/v1/chat/sessions/#{id}/messages", %{
               content: "Review [this page](reference#0)",
               submission_id: @submission,
               refs: [%{type: "document", id: @page}]
             })
             |> json_response(201)
  end

  test "the browser must authenticate to PMO; chat errors remain distinct", %{conn: conn} do
    assert %{"error" => "unauthorized"} =
             build_conn() |> get(~p"/api/v1/chat/sessions") |> json_response(401)

    for {upstream_status, error_text, status, error_code} <- [
          {404, "chat session not found", 404, "chat_session_not_found"},
          {401, "invalid credentials", 502, "chat_unauthorized"},
          {503, "maintenance", 503, "chat_unavailable"}
        ] do
      Req.Test.expect(__MODULE__, fn upstream ->
        upstream |> put_status(upstream_status) |> Req.Test.json(%{"error" => error_text})
      end)

      assert %{"error" => ^error_code, "details" => %{}} =
               conn |> get(~p"/api/v1/chat/sessions/#{@id}") |> json_response(status)
    end
  end

  test "archiving removes the session from the default list without deleting its history",
       %{conn: conn} do
    active = %{"id" => @id, "agent_id" => @agent, "title" => "Keep history", "status" => "active"}
    archived = %{active | "status" => "archived"}
    receipt = Map.put(archived, "workspace_id", @id)

    Req.Test.expect(__MODULE__, fn upstream ->
      assert %Plug.Conn{method: "GET", request_path: "/api/chat/sessions", query_string: ""} =
               upstream

      Req.Test.json(upstream, [active])
    end)

    assert conn |> get(~p"/api/v1/chat/sessions") |> json_response(200) == %{"data" => [active]}

    Req.Test.expect(__MODULE__, fn upstream ->
      assert upstream.method == "PATCH"
      assert upstream.request_path == "/api/chat/sessions/#{@id}/archive"
      assert get_req_header(upstream, "authorization") == ["Bearer #{@token}"]
      assert get_req_header(upstream, "x-workspace-id") == [@id]
      assert decoded_body(upstream) == %{"archived" => true}
      Req.Test.json(upstream, receipt)
    end)

    assert conn
           |> archive(%{"archived" => true})
           |> json_response(200) == %{"data" => archived}

    Req.Test.expect(__MODULE__, fn upstream ->
      assert %Plug.Conn{method: "GET", request_path: "/api/chat/sessions", query_string: ""} =
               upstream

      Req.Test.json(upstream, [])
    end)

    assert conn |> get(~p"/api/v1/chat/sessions?status=all") |> json_response(200) == %{
             "data" => []
           }

    Req.Test.expect(__MODULE__, fn upstream ->
      assert upstream.request_path == "/api/chat/sessions/#{@id}/messages/page"

      Req.Test.json(upstream, %{
        "has_more" => false,
        "messages" => [
          %{"id" => @page, "chat_session_id" => @id, "role" => "user", "content" => "Retained"}
        ]
      })
    end)

    assert %{"data" => %{"messages" => [%{"content" => "Retained"}]}} =
             conn |> get(~p"/api/v1/chat/sessions/#{@id}/messages") |> json_response(200)
  end

  test "archive requires PMO auth and a boolean true in the request body", %{conn: conn} do
    assert %{"error" => "unauthorized"} =
             build_conn() |> archive(%{"archived" => true}) |> json_response(401)

    for body <- [%{}, %{"archived" => false}, %{"archived" => "true"}] do
      assert %{"error" => "chat_invalid_request", "details" => %{}} =
               conn |> archive(body) |> json_response(422)
    end
  end

  test "archive failures return PMO chat errors without exposing upstream details", %{conn: conn} do
    Req.Test.expect(__MODULE__, fn upstream ->
      upstream |> put_status(503) |> Req.Test.json(%{"error" => "internal upstream details"})
    end)

    assert %{
             "error" => "chat_unavailable",
             "message" => "Multica chat is temporarily unavailable.",
             "details" => %{}
           } = conn |> archive(%{"archived" => true}) |> json_response(503)

    Req.Test.expect(__MODULE__, &Req.Test.transport_error(&1, :timeout))

    assert %{"error" => "chat_timeout", "details" => %{}} =
             conn |> archive(%{"archived" => true}) |> json_response(504)
  end

  test "chat pins a composer reference before forwarding and rejects expired pasted links",
       %{conn: conn, current_actor: actor} do
    req = insert(:requirement)

    document =
      insert(:document, requirement_id: req.id, status: :formal, kind: :general, locked: nil)

    base = insert(:document_revision, document: document)
    insert(:document_block, revision: base, role: :title, position: 0, content: "Original")

    assert {:ok, %{outcome: :working_copy_saved}} =
             Documents.update_content(document, actor, %{
               "base_revision_id" => base.id,
               "title" => "Candidate"
             })

    assert {:ok, %{proposals: [%{"id" => id}]}} = WorkingCopies.review(document)
    refute Repo.get(ChangeSnapshot, id)
    uri = "rinto://proposal/#{id}"

    Req.Test.expect(__MODULE__, fn upstream ->
      assert decoded_body(upstream)["content"] == "Review [the change](#{uri})"
      assert Repo.get!(ChangeSnapshot, id).change["after"] == "Candidate"
      upstream |> put_status(201) |> Req.Test.json(%{"message_id" => @page, "task_id" => @agent})
    end)

    assert %{"data" => %{"message_id" => @page}} =
             conn
             |> post(~p"/api/v1/chat/sessions/#{@id}/messages", %{
               content: "Review [the change](reference#0)",
               submission_id: @submission,
               refs: [%{type: "proposal", id: id}]
             })
             |> json_response(201)

    Agent.update(ChangeCache, &Map.delete(&1, document.id))
    assert {:ok, %{"after" => "Candidate"}} = WorkingCopies.show(document, id)
    expired = UUIDv7.generate()

    assert %{"error" => "proposal_expired", "details" => %{"proposal_id" => ^expired}} =
             conn
             |> recycle()
             |> authenticate()
             |> post(~p"/api/v1/chat/sessions/#{@id}/messages", %{
               content: "Review rinto://proposal/#{expired}",
               submission_id: UUIDv7.generate()
             })
             |> json_response(409)
  end

  defp archive(conn, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> patch(~p"/api/v1/chat/sessions/#{@id}/archive", JSON.encode!(body))
  end

  defp decoded_body(conn) do
    {:ok, body, _conn} = read_body(conn)
    JSON.decode!(body)
  end
end
