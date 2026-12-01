defmodule RintoPMOWeb.ChatChannelTest do
  use RintoPMOWeb.ChannelCase, async: false

  alias RintoPMO.MulticaChat.{Client, Events, Realtime}
  alias RintoPMOWeb.ChatSocket

  @session "018cccc4-7abf-7000-8000-000000000011"
  @other "018cccc4-7abf-7000-8000-000000000012"
  @agent "018cccc4-7abf-7000-8000-000000000013"
  @task "018cccc4-7abf-7000-8000-000000000014"
  @user_message "018cccc4-7abf-7000-8000-000000000015"
  @assistant_message "018cccc4-7abf-7000-8000-000000000016"

  setup {Req.Test, :set_req_test_to_shared}

  setup do
    old = Application.get_env(:rinto_pmo, Client)

    Application.put_env(:rinto_pmo, Client,
      origin: "https://multica.example.test",
      workspace_id: @session,
      token: "mul_fake_test_token",
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      if old,
        do: Application.put_env(:rinto_pmo, Client, old),
        else: Application.delete_env(:rinto_pmo, Client)
    end)

    fixture = start_supervised!({Agent, fn -> :running end})
    Req.Test.stub(__MODULE__, &upstream(&1, Agent.get(fixture, fn state -> state end)))
    {:ok, fixture: fixture}
  end

  test "authenticates with the PMO token and refuses a deleted or inaccessible session" do
    assert :error = connect(ChatSocket, %{"token" => "invalid"})

    assert {:error, %{error: :chat_session_not_found}} =
             subscribe_and_join(connect_as(), "chat:#{@other}")
  end

  test "recovers text on join, scopes frames to the confirmed task, and replaces text after reconnect",
       %{fixture: fixture} do
    assert {:ok, %{realtime: "disconnected"}, socket} =
             subscribe_and_join(connect_as(), "chat:#{@session}")

    assert_push "snapshot", %{
      history: %{"messages" => [%{"id" => @user_message}]},
      pending: %{"task_id" => @task, "text" => [%{"seq" => 0, "content" => "Earlier"}]}
    }

    publish_text(@other, "Other task")
    publish_text(@task, " during this reply")
    assert_push "text", %{task_id: @task, seq: 1, content: " during this reply"}
    refute_push "text", %{content: "Other task"}

    send(socket.channel_pid, {:multica_chat_connection, :disconnected})
    assert_push "realtime", %{status: "disconnected"}
    refute_push "finished", _

    Agent.update(fixture, fn _ -> :finished end)
    send(socket.channel_pid, {:multica_chat_connection, :ready})
    assert_push "realtime", %{status: "ready"}

    assert_push "snapshot", %{
      pending: nil,
      history: %{
        "messages" => [_, %{"id" => @assistant_message, "content" => "Earlier during this reply"}]
      }
    }

    publish_text(@task, "Late duplicate")
    refute_push "text", %{content: "Late duplicate"}
    refute_push "finished", _
  end

  test "does not conflate temporary failure with deletion", %{fixture: fixture} do
    assert {:ok, _, socket} = subscribe_and_join(connect_as(), "chat:#{@session}")
    assert_push "snapshot", _

    Agent.update(fixture, fn _ -> :unavailable end)
    assert_reply push(socket, "sync", %{}), :ok
    assert_push "sync_error", %{error: :chat_unavailable}
    refute_push "deleted", _

    Agent.update(fixture, fn _ -> :deleted end)
    assert_reply push(socket, "sync", %{}), :ok
    assert_push "deleted", %{error: :chat_session_not_found}
    publish_text(@task, "Late duplicate")
    refute_push "text", _
  end

  test "a live completion carries exactly one persisted message ID instead of another text fragment",
       %{fixture: fixture} do
    assert {:ok, _, _socket} = subscribe_and_join(connect_as(), "chat:#{@session}")
    assert_push "snapshot", _
    Agent.update(fixture, fn _ -> :finished end)

    payload = %{
      "chat_session_id" => @session,
      "task_id" => @task,
      "message_id" => @assistant_message,
      "created_at" => "2026-12-01T11:50:22Z",
      "content" => "Earlier during this reply"
    }

    publish("chat:done", payload)

    assert_push "finished", %{
      task_id: @task,
      message: %{"id" => @assistant_message, "content" => "Earlier during this reply"}
    }

    assert_push "snapshot", %{
      pending: nil,
      history: %{"messages" => [_, %{"id" => @assistant_message}]}
    }

    refute_push "text", _
  end

  defp upstream(%{path_info: ["api", "chat", "sessions", @session]} = conn, _) do
    Req.Test.json(conn, %{"id" => @session, "agent_id" => @agent, "status" => "active"})
  end

  defp upstream(%{path_info: ["api", "chat", "sessions", @session, "pending-task"]} = conn, state) do
    case state do
      :running ->
        Req.Test.json(conn, %{"task_id" => @task, "status" => "running"})

      :finished ->
        Req.Test.json(conn, %{"supports_queue" => true})

      :unavailable ->
        conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"error" => "maintenance"})

      :deleted ->
        missing(conn)
    end
  end

  defp upstream(
         %{path_info: ["api", "chat", "sessions", @session, "messages", "page"]} = conn,
         state
       ) do
    input = message(@user_message, "user", "Question")
    output = message(@assistant_message, "assistant", "Earlier during this reply")

    Req.Test.json(conn, %{
      "has_more" => false,
      "messages" => if(state == :finished, do: [input, output], else: [input])
    })
  end

  defp upstream(%{path_info: ["api", "tasks", @task, "messages"]} = conn, _state) do
    Req.Test.json(conn, [
      %{"task_id" => @task, "type" => "text", "seq" => 0, "content" => "Earlier"}
    ])
  end

  defp upstream(conn, _state), do: missing(conn)

  defp missing(conn),
    do: conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "chat session not found"})

  defp message(id, role, content),
    do: %{
      "id" => id,
      "chat_session_id" => @session,
      "task_id" => @task,
      "role" => role,
      "content" => content
    }

  defp publish_text(task, content),
    do:
      publish("task:message", %{
        "task_id" => task,
        "type" => "text",
        "seq" => 1,
        "content" => content
      })

  defp publish(type, payload),
    do: Realtime.publish(Events.project(%{"type" => type, "payload" => payload}))
end
