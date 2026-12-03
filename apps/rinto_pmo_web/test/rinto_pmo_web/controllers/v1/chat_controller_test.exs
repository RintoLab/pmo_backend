defmodule RintoPMOWeb.V1.ChatControllerTest do
  use RintoPMOWeb.ConnCase, async: false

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

  defp decoded_body(conn) do
    {:ok, body, _conn} = read_body(conn)
    JSON.decode!(body)
  end
end
