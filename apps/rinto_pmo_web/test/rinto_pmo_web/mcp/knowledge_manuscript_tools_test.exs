defmodule RintoPMOWeb.MCP.KnowledgeManuscriptToolsTest do
  use RintoPMOWeb.MCPHelpers,
    async: true,
    parameterize: [%{type: :fact}, %{type: :habit}]

  import Ecto.Query
  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.Documents.{Document, DocumentRevision, RevisionEvent}
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Fact, FactRevision}
  alias RintoPMO.Repo
  alias RintoPMOWeb.MCP.FixtureServer, as: Server
  alias RintoPMOWeb.MCPHelpers

  test "production tools require whole drafts, both pointers and an independent read grant", c do
    prefix = to_string(c.type)
    register = prefix <> "-register"
    propose = prefix <> "-propose_correction"
    confirm = prefix <> "-confirm"
    title = if c.type == :habit, do: "", else: "Title"
    draft = %{"title" => title, "markdown" => "A approved", "request_id" => "first"}

    assert_rejected_schema(register, Map.put(draft, "statement", "ignored"))
    assert_rejected_schema(register, Map.delete(draft, "title"))

    assert_rejected_schema(register, %{
      "subject" => "legacy",
      "statement" => "legacy",
      "request_id" => "old"
    })

    assert Repo.aggregate(Fact, :count) == 0

    assert {:ok, %{"id" => id, "revision_id" => a, "result" => "submitted"}} =
             call(Server, register, draft)

    assert {:ok, %{"id" => ^id, "revision_id" => ^a, "result" => "replayed"}} =
             call(Server, register, draft)

    assert %Fact{content_source: :dedicated, pending_revision_id: ^a} = Repo.get!(Fact, id)

    assert %FactRevision{subject: nil, statement: nil, document_revision_id: va} =
             Repo.get!(FactRevision, a)

    initial_replace = input(draft, id, nil, a, "initial-replace", "Not allowed")
    assert refusal!(call(Server, propose, initial_replace)) =~ "#{prefix}_revision_conflict"

    assert {:ok, %{status: "confirmed"}} =
             call(Server, confirm, %{
               "id" => id,
               "revision_id" => a,
               "expected_current_revision_id" => nil
             })

    b_input = input(draft, id, a, nil, "attempt-b", "B only pending")

    for key <- ["base_revision_id", "expected_pending_revision_id", "markdown", "title"] do
      assert_rejected_schema(propose, Map.delete(b_input, key))
    end

    assert_rejected_schema(propose, Map.put(b_input, "evidence", "old-only"))

    writer = grant(c, ["tool:" <> propose])
    assert refusal!(call(Server, propose, b_input, writer)) =~ "forbidden"
    allowed = grant(c, ["tool:" <> propose, "resource_template:rinto://#{prefix}/{id}"])

    assert {:ok, %{"revision_id" => b, "result" => "submitted"}} =
             call(Server, propose, b_input, allowed)

    c_input = input(draft, id, a, b, "attempt-c", "C replacement")
    stale = Map.put(c_input, "expected_pending_revision_id", nil)
    error = refusal!(call(Server, propose, stale, allowed))
    assert error =~ "#{prefix}_revision_conflict"
    refute error =~ b

    assert {:ok, %{"revision_id" => version_c, "result" => "submitted"}} =
             call(Server, propose, c_input, allowed)

    assert {:ok, %{"revision_id" => ^b, "result" => "replayed"}} =
             call(Server, propose, b_input, allowed)

    assert refusal!(call(Server, propose, Map.put(b_input, "markdown", "changed"), allowed)) =~
             "request_id_conflict"

    other = grant(c, ["tool:" <> propose, "tool:#{prefix}-show"], insert(:multica_agent))
    assert refusal!(call(Server, propose, b_input, other)) =~ "request_id_conflict"

    assert %{current_revision_id: ^a, pending_revision_id: ^version_c} = Repo.get!(Fact, id)

    assert %FactRevision{base_revision_id: ^a, document_revision_id: vc} =
             Repo.get!(FactRevision, version_c)

    vb = Repo.get!(FactRevision, b).document_revision_id
    assert %DocumentRevision{parent_id: ^va} = Repo.get!(DocumentRevision, vb)
    assert %DocumentRevision{parent_id: ^vb} = Repo.get!(DocumentRevision, vc)
    assert Repo.aggregate(FactRevision, :count) == 3
  end

  test "registration replay returns only its original receipt after both pointers change", c do
    register = "#{c.type}-register"
    draft = %{"title" => "A", "markdown" => "First manuscript", "request_id" => "register-once"}
    register_only = grant(c, ["tool:" <> register])

    assert %{"id" => id, "revision_id" => a, "content_document_id" => doc_id} =
             initial =
             wire_value(register_only, register, draft)

    identity = %{
      "id" => id,
      "#{c.type}_id" => id,
      "revision_id" => a,
      "content_document_id" => doc_id
    }

    identity = if c.type == :habit, do: Map.put(identity, "content_seq", 1), else: identity

    assert initial ==
             Map.merge(identity, %{
               "result" => "submitted",
               "current_revision_id" => nil,
               "pending_revision_id" => a
             })

    confirm(c.type, id, a)

    assert {:ok, %{"revision_id" => b}} =
             call(
               Server,
               "#{c.type}-propose_correction",
               input(draft, id, a, nil, "propose-after-register", "Second manuscript")
             )

    assert %{current_revision_id: ^a, pending_revision_id: ^b} = Repo.get!(Fact, id)
    counts = write_counts()

    replay = Map.put(identity, "result", "replayed")
    assert wire_value(register_only, register, draft) == replay
    assert write_counts() == counts
    assert %{current_revision_id: ^a, pending_revision_id: ^b} = Repo.get!(Fact, id)
  end

  test "proposal keys bind the canonical record and honor a stored noncanonical receipt", c do
    prefix = to_string(c.type)
    tool = "#{prefix}-propose_correction"
    draft = %{"title" => "A", "markdown" => "First manuscript", "request_id" => "register"}
    assert {:ok, %{"id" => id, "revision_id" => a}} = call(Server, "#{prefix}-register", draft)
    confirm(c.type, id, a)

    variant = String.upcase(id)
    params = input(draft, variant, a, nil, "one-correction", "Second manuscript")

    assert {:ok, %{"revision_id" => b, "result" => "submitted"} = submitted} =
             call(Server, tool, params)

    scopes =
      from(r in "knowledge_requests",
        where: r.operation == ^"#{prefix}_propose_correction" and r.request_id == "one-correction"
      )

    assert Repo.one(select(scopes, [r], r.scope)) == "library/" <> id
    counts = write_counts()
    replay = Map.put(submitted, "result", "replayed")
    canonical = %{params | "id" => id}
    assert {:ok, ^replay} = call(Server, tool, canonical)

    # Match the persisted layout from the old writer, without rerunning it.
    assert {1, _} = Repo.update_all(scopes, set: [scope: "library/" <> variant])
    assert {:ok, ^replay} = call(Server, tool, canonical)
    assert {:ok, ^replay} = call(Server, tool, params)

    different = %{
      canonical
      | "markdown" => "Another manuscript",
        "expected_pending_revision_id" => b
    }

    assert refusal!(call(Server, tool, different)) =~ "request_id_conflict"

    other = grant(c, ["tool:" <> tool, "tool:#{prefix}-show"], insert(:multica_agent))
    assert refusal!(call(Server, tool, canonical, other)) =~ "request_id_conflict"
    assert Repo.one(select(scopes, [r], r.scope)) == "library/" <> variant

    # An already divergent receipt set has no single authoritative result.
    {fingerprint, result} = Repo.one(select(scopes, [r], {r.fingerprint, r.result}))

    assert {1, _} =
             Repo.insert_all("knowledge_requests", [
               %{
                 operation: "#{prefix}_propose_correction",
                 scope: "library/" <> id,
                 request_id: "one-correction",
                 fingerprint: fingerprint,
                 result: %{result | "revision_id" => a}
               }
             ])

    assert refusal!(call(Server, tool, canonical)) =~ "request_id_conflict"
    assert %{current_revision_id: ^a, pending_revision_id: ^b} = Repo.get!(Fact, id)
    assert write_counts() == counts
  end

  test "a failed physical attachment binding rolls back all manuscript effects and the request reservation",
       c do
    tool = "#{c.type}-register"
    tables = [Fact, FactRevision, Document, DocumentRevision, RevisionEvent, Receipt, Oban.Job]
    before = Enum.map(tables, &Repo.aggregate(&1, :count))

    params = %{
      "title" => "Rollback",
      "markdown" => "[missing](rinto://attachment/#{Ecto.UUID.generate()})",
      "request_id" => "binding-failure"
    }

    failure = refusal!(call(Server, tool, params))
    assert failure =~ "validation_error"
    assert failure =~ "attachments"
    assert Enum.map(tables, &Repo.aggregate(&1, :count)) == before

    assert {:ok, %{"result" => "submitted", "revision_id" => revision}} =
             call(Server, tool, %{
               params
               | "markdown" => "A whole manuscript after a failed first attempt"
             })

    assert Repo.get!(FactRevision, revision).document_revision_id
  end

  defp wire_value(%{"authorization" => auth}, name, args) do
    version = "2026-07-28"
    method = "tools/call"

    request = %{
      jsonrpc: "2.0",
      id: 1,
      method: method,
      params: %{
        name: name,
        arguments: args,
        _meta: %{
          "io.modelcontextprotocol/protocolVersion" => version,
          "io.modelcontextprotocol/clientCapabilities" => %{}
        }
      }
    }

    assert %{"result" => %{"structuredContent" => result, "content" => [%{"text" => text}]}} =
             build_conn()
             |> put_req_header("authorization", auth)
             |> put_req_header("accept", "application/json, text/event-stream")
             |> put_req_header("content-type", "application/json")
             |> put_req_header("mcp-protocol-version", version)
             |> put_req_header("mcp-method", method)
             |> put_req_header("mcp-name", name)
             |> post("/mcp", JSON.encode!(request))
             |> json_response(200)

    assert JSON.decode!(text) == result
    result
  end

  defp confirm(type, id, revision) do
    assert {:ok, %{status: "confirmed"}} =
             call(Server, "#{type}-confirm", %{
               "id" => id,
               "revision_id" => revision,
               "expected_current_revision_id" => nil
             })
  end

  defp write_counts do
    Enum.map(
      [Fact, FactRevision, Document, DocumentRevision, RevisionEvent, Receipt, Oban.Job],
      &Repo.aggregate(&1, :count)
    )
  end

  defp input(draft, id, base, pending, request, body) do
    Map.merge(draft, %{
      "id" => id,
      "base_revision_id" => base,
      "expected_pending_revision_id" => pending,
      "request_id" => request,
      "markdown" => body
    })
  end

  defp grant(c, keys, agent \\ nil) do
    actor = agent || c.current_actor
    {:ok, _, token} = MCPHelpers.issue(c.human_actor, actor.id, keys)
    %{"authorization" => "Bearer " <> token}
  end

  defp assert_rejected_schema(name, payload) do
    assert {:error, %FastestMCP.Error{code: :invalid_params}} = call(Server, name, payload)
  end
end
