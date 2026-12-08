defmodule RintoPMO.MulticaChat.ClientTest do
  use ExUnit.Case, async: false

  import Plug.Conn

  alias RintoPMO.MulticaChat.{Client, Message}

  @workspace "018cccc4-7abf-7000-8000-000000000001"
  @agent "018cccc4-7abf-7000-8000-000000000002"
  @session "018cccc4-7abf-7000-8000-000000000003"
  @message "018cccc4-7abf-7000-8000-000000000004"
  @task "018cccc4-7abf-7000-8000-000000000005"
  @submission "018cccc4-7abf-7000-8000-000000000006"
  @token "mul_test_credential"
  @origin "https://multica.example.test"

  setup :verify_on_exit!

  defp verify_on_exit!(context), do: Req.Test.verify_on_exit!(context)

  setup do
    previous = Application.get_env(:rinto_pmo, Client)

    Application.put_env(:rinto_pmo, Client,
      origin: @origin,
      token: @token,
      workspace_id: @workspace,
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      if previous do
        Application.put_env(:rinto_pmo, Client, previous)
      else
        Application.delete_env(:rinto_pmo, Client)
      end
    end)
  end

  test "only projects agent identity and public display fields" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert %Plug.Conn{method: "GET", request_path: "/api/agents"} = conn
      assert fetch_query_params(conn).query_params == %{"include_archived" => "true"}
      assert get_req_header(conn, "authorization") == ["Bearer #{@token}"]
      assert get_req_header(conn, "x-workspace-id") == [@workspace]

      Req.Test.json(conn, [
        %{
          "id" => @agent,
          "name" => "Agent",
          "description" => "Architecture",
          "mcp_config" => "not public"
        }
      ])
    end)

    assert Client.agents() ==
             {:ok, [%{"id" => @agent, "name" => "Agent", "description" => "Architecture"}]}
  end

  test "uses the default session list and omits archived rows" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert %Plug.Conn{method: "GET", request_path: "/api/chat/sessions", query_string: ""} =
               conn

      Req.Test.json(conn, [
        %{"id" => @session, "agent_id" => @agent, "status" => "active"},
        %{"id" => @message, "agent_id" => @agent, "status" => "archived"}
      ])
    end)

    assert {:ok, [%{"id" => @session, "status" => "active"}]} = Client.sessions()
  end

  test "archive only accepts a receipt confirming the requested session was archived" do
    for {id, status} <- [{@session, "active"}, {@message, "archived"}] do
      Req.Test.expect(__MODULE__, fn conn ->
        Req.Test.json(conn, %{"id" => id, "agent_id" => @agent, "status" => status})
      end)

      assert Client.archive_session(@session) == {:error, :unexpected_response}
    end

    assert Client.archive_session("invalid-id") == {:error, :invalid_request}
  end

  test "first-message retries keep the upstream session and submission IDs" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert %Plug.Conn{method: "POST", request_path: "/api/chat/sessions"} = conn
      assert json_body(conn) == %{"agent_id" => @agent}

      conn
      |> put_status(201)
      |> Req.Test.json(%{"id" => @session, "agent_id" => @agent, "status" => "active"})
    end)

    assert {:ok, %{"id" => id}} = Client.create_session(@agent)

    assert {:ok, content} =
             Message.content("Question [plan](reference#0)", [
               %{"type" => "document", "id" => @message}
             ])

    assert content == "Question [plan](rinto://document/#{@message})"

    Req.Test.expect(__MODULE__, 2, fn conn ->
      assert conn.request_path == "/api/chat/sessions/#{@session}/messages"
      assert json_body(conn) == %{"content" => content, "submission_id" => @submission}

      conn
      |> put_status(201)
      |> Req.Test.json(%{"message_id" => @message, "task_id" => @task, "queued" => false})
    end)

    assert {:ok, %{"message_id" => @message, "task_id" => @task}} =
             Client.send_message(id, content, @submission)

    assert {:ok, %{"message_id" => @message, "task_id" => @task}} =
             Client.send_message(id, content, @submission)
  end

  test "an ambiguous write is reported without automatically replaying it" do
    Req.Test.expect(__MODULE__, fn conn -> Req.Test.transport_error(conn, :timeout) end)
    assert Client.send_message(@session, "Question", @submission) == {:error, :timeout}
  end

  test "uses the paired upstream cursor without truncating nanoseconds" do
    time = "2026-12-01T09:10:11.123456789Z"
    cursor = %{"created_at" => time, "id" => @message}

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/api/chat/sessions/#{@session}/messages/page"

      assert fetch_query_params(conn).query_params == %{
               "before_created_at" => time,
               "before_id" => @message
             }

      Req.Test.json(conn, %{
        "has_more" => true,
        "next_cursor" => cursor,
        "messages" => [
          %{
            "id" => @message,
            "chat_session_id" => @session,
            "role" => "user",
            "content" => "Same message"
          }
        ]
      })
    end)

    assert {:ok, %{"messages" => [%{"content" => "Same message"}], "next_cursor" => ^cursor}} =
             Client.messages(@session, cursor)
  end

  test "rejects messages returned under another session instead of leaking them" do
    Req.Test.expect(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "has_more" => false,
        "messages" => [
          %{
            "id" => @message,
            "chat_session_id" => @workspace,
            "role" => "user",
            "content" => "Wrong session"
          }
        ]
      })
    end)

    assert Client.messages(@session) == {:error, :unexpected_response}
  end

  test "only an explicit upstream session-not-found response means deletion" do
    for {status, message, expected} <- [
          {404, "chat session not found", :session_not_found},
          {404, "route not found", :unexpected_response},
          {401, "invalid token", :unauthorized},
          {403, "forbidden", :forbidden},
          {409, "chat session is archived", :archived},
          {503, "maintenance", :unavailable}
        ] do
      Req.Test.expect(__MODULE__, fn conn ->
        conn |> put_status(status) |> Req.Test.json(%{"error" => message})
      end)

      assert Client.send_message(@session, "Question", @submission) == {:error, expected}
    end
  end

  test "ignores non-text or unrelated task transcript rows" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/api/tasks/#{@task}/messages"
      assert fetch_query_params(conn).query_params == %{"since" => "4"}

      Req.Test.json(conn, [
        %{"seq" => 4, "task_id" => @task, "type" => "text", "content" => "Already known"},
        %{"seq" => 5, "task_id" => @task, "type" => "text", "content" => "Text"},
        %{"seq" => 6, "task_id" => @task, "type" => "tool_result", "content" => "Internal"},
        %{"seq" => 7, "task_id" => @session, "type" => "text", "content" => "Unrelated"}
      ])
    end)

    assert Client.transcript(@task, 4) == {:ok, [%{"seq" => 5, "content" => "Text"}]}
  end

  test "recovers the pending task from the session rather than exposing a task search" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/api/chat/sessions/#{@session}/pending-task"
      Req.Test.json(conn, %{"task_id" => @task, "status" => "running", "can_supplement" => false})
    end)

    assert Client.pending_task(@session) == {:ok, %{"task_id" => @task, "status" => "running"}}

    Req.Test.expect(__MODULE__, fn conn -> Req.Test.json(conn, %{"supports_queue" => true}) end)
    assert Client.pending_task(@session) == {:ok, nil}
  end

  test "does not follow redirects with the server credential" do
    Req.Test.expect(__MODULE__, fn conn ->
      conn
      |> put_resp_header("location", "https://other.example.test/agents")
      |> send_resp(302, "")
    end)

    assert Client.agents() == {:error, :unexpected_response}
  end

  test "refuses malformed IDs and non-HTTPS configuration before sending credentials" do
    assert Client.get_session("../../not-a-session") == {:error, :invalid_request}
    settings = Application.fetch_env!(:rinto_pmo, Client)

    Application.put_env(
      :rinto_pmo,
      Client,
      Keyword.put(settings, :origin, "http://multica.example.test")
    )

    assert Client.agents() == {:error, :not_configured}
  end

  defp json_body(conn) do
    {:ok, body, _conn} = read_body(conn)
    JSON.decode!(body)
  end
end
