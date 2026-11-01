defmodule RintoPMOWeb.MCP.ServerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias FastestMCP.Tools.Result
  alias RintoPMO.DocumentsMock
  alias RintoPMO.ProjectsMock
  alias RintoPMO.TasksMock
  alias RintoPMOWeb.MCP.Guides
  alias RintoPMOWeb.MCP.Server

  # What the CLI's configuration amounts to: the installation's one token, and,
  # inside a topic, the topic's id.
  defp caller(conversation_id \\ nil) do
    headers =
      if conversation_id, do: %{"x-rinto-conversation-id" => conversation_id}, else: %{}

    %{
      "authorization" => "Bearer #{RintoPMO.Actors.configured_token()}",
      "headers" => headers
    }
  end

  defp call(tool, args, auth_input \\ caller()) do
    FastestMCP.call_tool(Server, tool, args, auth_input: auth_input)
  end

  # A refusal is a result the model reads, not a protocol error.
  defp refusal!({:ok, %Result{is_error: true, content: content}}), do: text(content)

  defp text([%{type: "text", text: text}]), do: text
  defp text([%{"type" => "text", "text" => text}]), do: text
  defp text(text) when is_binary(text), do: text

  describe "authentication" do
    test "refuses a call without the token" do
      assert {:error, %FastestMCP.Error{code: :unauthorized}} =
               call("task_show", %{"task_id" => UUIDv7.generate()}, %{"headers" => %{}})
    end

    test "refuses a wrong token" do
      assert {:error, %FastestMCP.Error{code: :unauthorized}} =
               call("task_show", %{"task_id" => UUIDv7.generate()}, %{
                 "authorization" => "Bearer not-the-token"
               })
    end
  end

  describe "guide" do
    test "the instructions list every guide by when to read it" do
      instructions = Guides.instructions()

      for name <- Guides.names() do
        assert instructions =~ "- #{name}: "
      end

      assert "rinto-task-execution" in Guides.names()
    end

    test "serves the skill's own text behind the CLI-to-tool table" do
      assert {:ok, guide} = call("guide", %{"name" => "rinto-task-execution"})

      assert guide =~ "| `rinto-pmo task claim <task-id>` | `task_claim` |"
      assert guide =~ "# 执行 Rinto 任务与查阅项目文档"
      refute guide =~ "description: "
    end

    test "an unknown name fails schema validation before the handler" do
      assert {:error, %FastestMCP.Error{code: :invalid_params}} =
               call("guide", %{"name" => "rinto-nothing"})
    end
  end

  describe "task_list" do
    test "reads typed arguments through the REST filter parser" do
      task = insert(:task)

      expect(TasksMock, :list_tasks, fn filter ->
        assert filter == %{
                 assignee_id: nil,
                 live: true,
                 priority: 1,
                 scheduled: false,
                 sort: :plan
               }

        [task]
      end)

      assert {:ok, %{tasks: [row]}} =
               call("task_list", %{
                 "assignee_id" => "none",
                 "live" => true,
                 "priority" => 1,
                 "scheduled" => false,
                 "sort" => "plan"
               })

      assert row.id == task.id
      assert row.title == task.title
      refute Map.has_key?(row, :description)
    end

    test "scopes to a project by slug" do
      project = insert(:project)

      expect(ProjectsMock, :get_active_project_by_slug!, fn slug ->
        assert slug == project.slug
        project
      end)

      expect(TasksMock, :list_tasks, fn ^project, %{} -> [] end)

      assert {:ok, %{tasks: []}} = call("task_list", %{"project_slug" => project.slug})
    end

    test "an id that is not one is refused as REST refuses it" do
      assert refusal!(call("task_list", %{"repo_id" => "nope"})) ==
               "server returned 400 (bad_request): The request is invalid.\n  repo_id: is invalid"
    end
  end

  describe "moving a task" do
    test "claims as the token's actor, whatever the arguments say", %{current_actor: actor} do
      task = insert(:task)
      actor_id = actor.id

      expect(TasksMock, :get_task!, fn id ->
        assert id == task.id
        task
      end)

      expect(TasksMock, :claim_task, fn ^task, ^actor_id ->
        {:ok, %{task | assignee_id: actor_id}}
      end)

      assert {:ok, %{assignee_id: ^actor_id}} = call("task_claim", %{"task_id" => task.id})
    end

    test "losing a claim race reads as the server's refusal" do
      task = insert(:task)
      winner_id = insert(:actor).id

      expect(TasksMock, :get_task!, fn _id -> task end)

      expect(TasksMock, :claim_task, fn ^task, _actor_id ->
        {:error, :task_already_claimed, %{assignee_id: winner_id, status: :open}}
      end)

      message = refusal!(call("task_claim", %{"task_id" => task.id}))

      assert message =~ ~r/^server returned 409 \(task_already_claimed\): /
      assert message =~ "  assignee_id: #{winner_id}"
      assert message =~ "  status: open"
    end

    test "completes with the minutes the caller reports", %{current_actor: actor} do
      task = insert(:task)
      actor_id = actor.id

      expect(TasksMock, :get_task!, fn _id -> task end)

      expect(TasksMock, :transition_task, fn ^task, :complete, ^actor_id, attrs ->
        assert attrs == %{"actual_minutes" => 90}
        {:ok, %{task | status: :done}}
      end)

      assert {:ok, %{status: :done}} =
               call("task_complete", %{"task_id" => task.id, "actual_minutes" => 90})
    end

    test "a task that is not there is a 404" do
      expect(TasksMock, :get_task!, fn _id ->
        raise Ecto.NoResultsError, queryable: RintoPMO.Tasks.Task
      end)

      assert refusal!(call("task_show", %{"task_id" => UUIDv7.generate()})) =~
               ~r/^server returned 404 \(not_found\): /
    end
  end

  describe "doc_show" do
    setup do
      document = insert(:document)
      revision = insert(:document_revision, document: document, title: "Rollout")

      blocks = [
        insert(:document_block, revision: revision, position: 0, content: "## One\n\nFirst"),
        insert(:document_block, revision: revision, position: 1, content: "## Two\n\nSecond")
      ]

      %{document: %{document | latest_revision: %{revision | blocks: blocks}}, blocks: blocks}
    end

    test "prints the committed text with what a proposal needs to name", %{
      document: document,
      blocks: [first, _second]
    } do
      expect(DocumentsMock, :get_document!, fn _id -> document end)

      assert {:ok, text} =
               call("doc_show", %{"document_id" => document.id, "with_block_ids" => true})

      assert text =~ ~r/\A# Rollout\n\n/
      assert text =~ "<!-- project_id: #{document.project_id} -->"
      assert text =~ "<!-- base_revision_id: #{document.latest_revision.id} -->"
      assert text =~ "[#{first.block_id}]\n## One\n\nFirst\n\n["
    end

    test "the working view needs a topic" do
      assert refusal!(call("doc_show", %{"document_id" => UUIDv7.generate(), "working" => true})) =~
               "a working copy belongs to a topic"
    end

    test "the working view marks this topic's own text", %{document: document} do
      conversation_id = insert(:conversation).id
      revision_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(DocumentsMock, :conversation_document_view, fn ^document, ^conversation_id ->
        {:ok,
         %{
           revision_id: revision_id,
           title: "Rollout",
           blocks: [
             %{
               block_id: UUIDv7.generate(),
               position: 0,
               content: "Mine",
               proposal_id: UUIDv7.generate(),
               proposed?: true,
               other_proposals: 2
             }
           ],
           unapplicable: []
         }}
      end)

      assert {:ok, text} =
               call(
                 "doc_show",
                 %{"document_id" => document.id, "working" => true},
                 caller(conversation_id)
               )

      assert text ==
               """
               # Rollout

               <!-- base_revision_id: #{revision_id} -->

               * your topic's proposal, not the committed text
               ! 2 other topic(s) also want this block changed
               Mine\
               """
    end
  end

  describe "doc_propose" do
    test "needs a topic" do
      assert refusal!(
               call("doc_propose", %{
                 "document_id" => UUIDv7.generate(),
                 "base_revision_id" => UUIDv7.generate(),
                 "body" => "x"
               })
             ) =~ "a proposal belongs to a topic"
    end

    test "needs exactly one of the three inputs" do
      args = %{
        "document_id" => UUIDv7.generate(),
        "base_revision_id" => UUIDv7.generate(),
        "title" => "New",
        "body" => "x"
      }

      assert refusal!(call("doc_propose", args, caller(UUIDv7.generate()))) =~
               "nothing to propose"
    end

    test "proposes one block as the topic, and names what came back" do
      document = insert(:document)
      proposal = insert(:block_proposal, document: document, content: "## Two, tighter")
      conversation_id = UUIDv7.generate()
      base_revision_id = UUIDv7.generate()

      expect(DocumentsMock, :get_document!, fn _id -> document end)

      expect(DocumentsMock, :propose_block, fn ^document, attrs ->
        assert attrs == %{
                 "conversation_id" => conversation_id,
                 "change_summary" => "Tighten",
                 "content" => "## Two, tighter",
                 "base_revision_id" => base_revision_id,
                 "block_id" => proposal.block_id
               }

        {:ok,
         %{
           proposals: [proposal],
           summary: %{changed: 1, added: 0, removed: 0, moved: 0},
           superseded: [],
           contended: []
         }}
      end)

      assert {:ok, report} =
               call(
                 "doc_propose",
                 %{
                   "document_id" => document.id,
                   "base_revision_id" => base_revision_id,
                   "block_id" => proposal.block_id,
                   "body" => "## Two, tighter",
                   "change_summary" => "Tighten"
                 },
                 caller(conversation_id)
               )

      assert report =~ ~r/^proposed \w+ update #{proposal.id}, awaiting review$/m
      assert report =~ "  1 changed, 0 added, 0 removed, 0 moved"
    end
  end

  # Through the router and the endpoint, as a client reaches it: the host
  # check, the challenge on a missing token, and the topic header reaching the
  # handler.
  describe "over HTTP" do
    test "lists the tools for the token's holder", %{conn: conn} do
      conn = mcp_request(conn, "tools/list")

      assert %{"result" => %{"tools" => tools}} = json_response(conn, 200)

      assert Enum.sort(Enum.map(tools, & &1["name"])) ==
               ~w(doc_propose doc_show guide task_claim task_complete task_list task_release task_show task_start)
    end

    test "answers a missing token with the challenge MCP clients look for" do
      conn = mcp_request(build_conn(), "tools/list")

      assert conn.status == 401
      assert [_challenge] = get_resp_header(conn, "www-authenticate")
    end

    test "carries the topic header to the tool", %{conn: conn} do
      conversation_id = UUIDv7.generate()

      conn =
        conn
        |> put_req_header("x-rinto-conversation-id", conversation_id)
        |> mcp_request("tools/call", %{
          "name" => "doc_propose",
          "arguments" => %{
            "document_id" => UUIDv7.generate(),
            "base_revision_id" => UUIDv7.generate(),
            "title" => "New",
            "body" => "x"
          }
        })

      # Past the topic check, which is what the header is for, and stopped at
      # the input check: a request with no topic would have stopped first.
      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ "nothing to propose"
    end
  end

  defp mcp_request(conn, method, params \\ %{}) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", meta)
    }

    conn = if name = params["name"], do: put_req_header(conn, "mcp-name", name), else: conn

    conn
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("mcp-protocol-version", "2026-07-28")
    |> put_req_header("mcp-method", method)
    |> post("/mcp", JSON.encode!(body))
  end
end
