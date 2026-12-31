defmodule RintoPMOWeb.MCP.FactToolsTest do
  use RintoPMOWeb.ConnCase, async: true

  import Ecto.Query

  alias RintoPMO.{AIMock, MCPCredentials, Repo}
  alias RintoPMO.Documents.{Chunk, ChunkIndex, ChunkIndexState}
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Fact, FactRevision, Facts, Habits, Labels}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMOWeb.MCPHelpers

  @version "2026-07-28"
  @read ~w(fact-list fact-show)
  @write ~w(fact-register fact-propose_correction fact-confirm fact-reject fact-bind_label fact-unbind_label)

  setup %{current_actor: human} do
    agent = insert(:multica_agent)
    {:ok, owner: human, agent: agent, token: issue(human, agent, @read ++ @write)}
  end

  test "formal and candidate reads are distinct; confirm and reject grants are independent", %{
    token: token,
    owner: owner,
    agent: agent
  } do
    confirmer = issue(owner, agent, ["fact-confirm"])
    rejecter = issue(owner, owner, ["fact-reject"])
    assert tools(confirmer) == ["fact-confirm"]
    assert tools(rejecter) == ["fact-reject"]
    assert tools(token) == Enum.sort(@read ++ @write)

    {id, r1} = register_legacy(token, %{evidence: "First evidence"})
    confirmed = review(id, r1, nil)
    rejected = target(id, r1)
    assert_hidden(confirmer, "fact-reject", rejected)
    assert_hidden(rejecter, "fact-confirm", confirmed)
    assert value(token, "fact-list") == []
    assert refusal(token, "fact-show", %{id: id}) =~ "404 (not_found)"
    assert refusal(token, "fact-show", %{id: UUIDv7.generate()}) =~ "404 (not_found)"

    assert [
             %{
               "fact_id" => ^id,
               "revision_id" => ^r1,
               "statement" => statement_r1,
               "proposed_by" => proposer,
               "reviewable" => true
             }
           ] = candidates()

    assert statement_r1 =~ "First evidence"
    assert proposer == agent.id

    assert value(confirmer, "fact-confirm", confirmed) == decision(id, r1, "confirmed")
    assert Repo.get!(FactRevision, r1).reviewed_by == agent.id
    assert value(confirmer, "fact-confirm", confirmed) == decision(id, r1, "already_processed")
    assert [^r1] = changes(id, "confirmed")
    assert refusal(rejecter, "fact-reject", rejected) =~ "409 (fact_revision_conflict)"

    essential = value(token, "fact-show", %{id: id})

    assert %{
             "labels" => [],
             "fact_id" => ^id,
             "revision_id" => ^r1,
             "content_source" => "dedicated",
             "title" => "Subject",
             "summary" => summary
           } = essential

    assert summary =~ "Original"
    assert is_binary(essential["content_document_id"])
    assert [Map.drop(essential, ["labels", "content_document_id"])] == value(token, "fact-list")
    full = value(token, "fact-show", %{id: id, view: "full"})
    assert full["fact_id"] == id
    assert full["revision_id"] == r1
    assert full["content_document_id"] == essential["content_document_id"]
    assert full["markdown"] =~ "First evidence"
    assert full["reviewed_by"] == agent.id
    assert [Map.delete(full, "content_document_id")] == value(token, "fact-list", %{view: "full"})

    r2 = propose_legacy(token, id, r1, "evidence-only", %{evidence: "Additional evidence"})

    assert [
             %{
               "revision_id" => ^r2,
               "statement" => statement_r2
             }
           ] =
             candidates()

    assert statement_r2 =~ "Original" and statement_r2 =~ "Additional evidence"

    assert ^full = value(token, "fact-show", %{id: id, view: "full"})

    assert value(confirmer, "fact-confirm", confirmed) == decision(id, r1, "already_processed")
    conflict = refusal(rejecter, "fact-reject", rejected)
    assert conflict =~ "409 (fact_revision_conflict)"
    refute conflict =~ r2
    refute conflict =~ "pending_revision_id"
    assert [^r1] = changes(id, "confirmed")
    assert %{current_revision_id: ^r1, pending_revision_id: ^r2} = Repo.get!(Fact, id)

    assert value(rejecter, "fact-reject", target(id, r2)) == decision(id, r2, "rejected")
    assert Repo.get!(FactRevision, r2).reviewed_by == owner.id
    assert Repo.get!(Fact, id).current_revision_id == r1

    assert value(rejecter, "fact-reject", target(id, r2)) ==
             decision(id, r2, "already_processed")

    assert [^r2] = changes(id, "rejected")
    assert [] = candidates()

    assert [%{"revision_id" => ^r2, "status" => "rejected"}] =
             candidates(%{status: "rejected"})

    assert [%{"revision_id" => ^r1}] = value(token, "fact-list")
  end

  test "N1 keeps explicit null distinct from omission and requires a fresh complete manuscript",
       %{token: token} do
    assert %{"id" => id, "revision_id" => r1, "result" => "submitted"} =
             value(token, "fact-register", %{
               title: "Old title",
               markdown: "Do not inherit",
               request_id: "first"
             })

    payload = %{
      id: id,
      base_revision_id: nil,
      expected_pending_revision_id: r1,
      request_id: "pre-rejection",
      title: "",
      markdown: "New statement"
    }

    conflict = refusal(token, "fact-propose_correction", payload)
    assert conflict =~ "409 (fact_revision_conflict)"
    refute conflict =~ "current_revision_id"
    refute conflict =~ r1

    assert %{"revision_id" => ^r1} = value(token, "fact-reject", target(id, r1))
    payload = %{payload | expected_pending_revision_id: nil, request_id: "resubmit"}

    for required <- [:base_revision_id, :expected_pending_revision_id, :title, :markdown] do
      assert_invalid(token, "fact-propose_correction", Map.delete(payload, required))
    end

    assert_invalid(token, "fact-propose_correction", Map.put(payload, :evidence, "Old fields"))
    assert_invalid(token, "fact-propose_correction", %{payload | markdown: "  "})

    assert %{"revision_id" => r2, "result" => "submitted"} =
             value(token, "fact-propose_correction", payload)

    assert %{"revision_id" => ^r2, "result" => "replayed"} =
             value(token, "fact-propose_correction", payload)

    assert refusal(token, "fact-propose_correction", %{payload | title: "Changed"}) =~
             "409 (request_id_conflict)"

    assert Repo.aggregate(Fact, :count) == 1

    assert [
             %{
               "revision_id" => ^r2,
               "base_revision_id" => nil,
               "evidence" => nil,
               "applies_to" => nil,
               "current_revision_id" => nil
             }
           ] = candidates()

    assert [%{"revision_id" => ^r1}] = candidates(%{status: "rejected"})
    assert [^r2] = changes(id, "corrected")

    assert %{"revision_id" => ^r2} = value(token, "fact-reject", target(id, r2))

    assert %{"revision_id" => r3} =
             value(token, "fact-propose_correction", %{
               payload
               | title: "Another",
                 request_id: "resubmit-again"
             })

    assert [%{"revision_id" => ^r3}] = candidates()
    assert value(token, "fact-confirm", review(id, r3, nil)) == decision(id, r3, "confirmed")
    assert Repo.get!(Fact, id).current_revision_id == r3

    conflict = refusal(token, "fact-propose_correction", %{payload | request_id: "after-confirm"})
    assert conflict =~ "409 (fact_revision_conflict)"
    refute conflict =~ r3

    assert %{"result" => "unchanged", "revision_id" => ^r3} =
             value(token, "fact-propose_correction", %{
               payload
               | base_revision_id: r3,
                 title: "Another",
                 request_id: "no-op"
             })

    assert %{"revision_id" => r4} =
             value(token, "fact-propose_correction", %{
               payload
               | base_revision_id: r3,
                 markdown: "New complete manuscript",
                 request_id: "correction"
             })

    assert Enum.sort(changes(id, "corrected")) == Enum.sort([r2, r3, r4])
  end

  test "superseded decisions conflict, replays don't revive candidates, and history is confirmed only",
       %{
         token: token,
         owner: owner
       } do
    other = issue(owner, insert(:multica_agent), ["fact-propose_correction"])
    {id, a} = register_legacy(token, %{evidence: "Evidence"})
    first = review(id, a, nil)
    assert value(token, "fact-confirm", first) == decision(id, a, "confirmed")
    assert Repo.get!(Fact, id).current_revision_id == a
    b = propose_legacy(token, id, a, "b", %{statement: "B"})
    pending = propose_legacy(other, id, a, "a-prime", %{statement: "A′", evidence: nil})

    for {tool, args} <- [{"fact-confirm", review(id, b, a)}, {"fact-reject", target(id, b)}] do
      conflict = refusal(token, tool, args)
      assert conflict =~ "409 (fact_revision_conflict)"
      refute conflict =~ "current_revision_id"
      refute conflict =~ "pending_revision_id"
      refute conflict =~ pending
      assert %{current_revision_id: ^a, pending_revision_id: ^pending} = Repo.get!(Fact, id)
    end

    assert [] = changes(id, "rejected")
    assert ^b = propose_legacy(token, id, a, "b", %{statement: "B"})
    assert [%{"revision_id" => ^pending}] = candidates()
    assert %{"status" => "rejected"} = value(token, "fact-reject", target(id, pending))
    assert [] = candidates()

    assert [%{"revision_id" => ^pending}] =
             candidates(%{status: "rejected"})

    c = propose_legacy(other, id, a, "c", %{statement: "C", evidence: nil, applies_to: nil})
    assert value(token, "fact-confirm", review(id, c, a)) == decision(id, c, "confirmed")
    assert value(token, "fact-confirm", first) == decision(id, a, "already_processed")

    conflict = refusal(token, "fact-confirm", review(id, b, a))
    assert conflict =~ "409 (fact_revision_conflict)"
    refute conflict =~ c
    assert %{current_revision_id: ^c, pending_revision_id: nil} = Repo.get!(Fact, id)

    d = propose_legacy(token, id, c, "d", %{statement: "D pending"})

    assert %{
             "revision_id" => ^c,
             "content_source" => "dedicated",
             "revisions" => [
               %{
                 "revision_id" => ^d,
                 "status" => "pending",
                 "classification" => "current_pending"
               },
               %{
                 "revision_id" => ^c,
                 "status" => "confirmed",
                 "classification" => "current_confirmed"
               },
               %{
                 "revision_id" => ^pending,
                 "status" => "rejected",
                 "classification" => "rejected"
               },
               %{"revision_id" => ^b, "classification" => "superseded"},
               %{
                 "revision_id" => ^a,
                 "markdown" => a_markdown,
                 "classification" => "historical_confirmed"
               }
             ]
           } =
             value(token, "fact-show", %{id: id, include_revisions: true, view: "full"})

    assert a_markdown =~ "Evidence"

    assert %{"revisions" => history} =
             value(token, "fact-show", %{id: id, include_revisions: true})

    for revision <- history, do: refute(Map.has_key?(revision, "evidence"))
    assert_invalid(token, "fact-list", %{include_revisions: true})

    for args <- [%{}, %{view: "full"}, %{status: "confirmed"}] do
      assert %{
               "error" => %{
                 "code" => -32_602,
                 "data" => %{"fastestmcp" => %{"code" => "not_found"}}
               }
             } =
               call(token, "fact-list_candidates", args)
    end

    assert_invalid(token, "fact-show", %{id: id, view: "management"})
  end

  test "labels only bind existing items; label filtering precedes semantic retrieval", %{
    token: token
  } do
    {:ok, one} = RintoPMO.PropertyFixture.label("scope", "one")
    {:ok, two} = RintoPMO.PropertyFixture.label("scope", "two")
    {a, ar} = register_legacy(token, %{statement: "Both"})
    {b, br} = register_legacy(token, %{statement: "One", request_id: "second"})
    {_pending, _pr} = register_legacy(token, %{statement: "Unconfirmed", request_id: "third"})

    assert value(token, "fact-confirm", review(a, ar, nil)) == decision(a, ar, "confirmed")
    assert value(token, "fact-confirm", review(b, br, nil)) == decision(b, br, "confirmed")
    assert Repo.get!(Fact, a).current_revision_id == ar
    assert Repo.get!(Fact, b).current_revision_id == br

    for {id, label_id} <- [{a, one.id}, {a, one.id}, {a, two.id}, {b, one.id}] do
      assert %{"id" => ^label_id} = value(token, "fact-bind_label", %{id: id, label_id: label_id})
    end

    assert [^ar, ^ar] = changes(a, "label_bound")

    assert JSON.decode!(refusal(token, "fact-bind_label", %{id: a, label_id: UUIDv7.generate()})) ==
             %{"code" => "not_found"}

    assert_invalid(token, "fact-bind_label", %{
      id: a,
      label_id: one.id,
      name: "No implicit create"
    })

    assert length(Labels.list()) == 2

    ids = %{label_ids: [one.id, two.id, one.id]}
    assert [%{"fact_id" => ^a}] = value(token, "fact-list", ids)

    assert Enum.sort(
             Enum.map(
               value(token, "fact-list", Map.put(ids, :label_match, "any")),
               & &1["fact_id"]
             )
           ) == Enum.sort([a, b])

    assert_invalid(token, "fact-list", %{label_ids: []})
    assert refusal(token, "fact-list", %{label_match: "any"}) =~ "validation_error"
    assert refusal(token, "fact-list", Map.put(ids, :q, "semantic")) =~ "fact_index_updating"

    vector = [1.0 | List.duplicate(0.0, 1_023)]
    phys_ar = Repo.get!(FactRevision, ar).document_revision_id
    profile = ChunkIndex.profile()

    from(ch in Chunk,
      where: ch.revision_id == ^phys_ar and ch.index_profile == ^profile
    )
    |> Repo.update_all(set: [embedding: Pgvector.new(vector)])

    from(s in ChunkIndexState,
      where: s.revision_id == ^phys_ar and s.index_profile == ^profile
    )
    |> Repo.update_all(set: [state: :ready])

    expect(AIMock, :embed_query, fn "semantic" -> {:ok, vector} end)

    expect(AIMock, :rerank, fn "semantic", texts ->
      assert Enum.any?(texts, &String.contains?(&1, "Both"))
      {:ok, Enum.with_index(texts, fn _t, idx -> %{index: idx, score: 0.9} end)}
    end)

    assert [row] = value(token, "fact-list", Map.merge(ids, %{q: "semantic", limit: 1}))
    assert row["revision_id"] == ar
    refute Map.has_key?(row, "evidence")

    assert refusal(token, "fact-list", Map.merge(ids, %{q: "semantic", label_match: "any"})) =~
             "fact_index_updating"

    binding = %{id: a, label_id: two.id}
    assert %{"unbound" => true} = value(token, "fact-unbind_label", binding)
    assert %{"unbound" => false} = value(token, "fact-unbind_label", binding)
    assert [^ar] = changes(a, "label_unbound")
    assert [] = value(token, "fact-list", ids)
  end

  test "valid Fact grants do not read or mutate a known Habit ID", %{token: token, agent: agent} do
    audit = %{actor_id: agent.id, channel: "mcp"}
    {fact, revision} = register_legacy(token, %{})

    assert value(token, "fact-confirm", review(fact, revision, nil)) ==
             decision(fact, revision, "confirmed")

    assert Repo.get!(Fact, fact).current_revision_id == revision

    assert {:ok, %{"habit_id" => habit, "pending_revision_id" => first}} =
             LegacyKnowledgeFixture.register(
               Habits,
               %{statement: "A preference", request_id: "register"},
               audit
             )

    assert candidates() == []
    assert refusal(token, "fact-confirm", review(habit, first, nil)) =~ "404 (not_found)"
    assert refusal(token, "fact-reject", target(habit, first)) =~ "404 (not_found)"
    assert {:ok, _} = Habits.confirm(review(habit, first, nil), audit)
    assert [%{"fact_id" => ^fact}] = value(token, "fact-list")
    assert refusal(token, "fact-show", %{id: habit}) =~ "404 (not_found)"
    assert refusal(token, "fact-show", %{id: habit, include_revisions: true}) =~ "404 (not_found)"

    assert {:ok, label} = RintoPMO.PropertyFixture.label("topic", "mixed")
    args = %{id: habit, label_id: label.id}
    assert JSON.decode!(refusal(token, "fact-bind_label", args)) == %{"code" => "not_found"}
    assert {:ok, []} = Habits.list_labels(habit)
    assert {:ok, ^label} = Habits.bind_label(habit, {:id, label.id}, audit)
    assert JSON.decode!(refusal(token, "fact-unbind_label", args)) == %{"code" => "not_found"}
    assert {:ok, [^label]} = Habits.list_labels(habit)

    assert_hidden(token, "habit_show", %{id: habit})
    assert_hidden(token, "habit_search", %{q: "preference"})
    assert_hidden(token, "habit_update", %{id: habit, expected_content_seq: 1, body: "new"})
  end

  test "show-only grants can explicitly see a rejected fact without exposing it through effective reads",
       %{token: token, owner: owner, agent: agent} do
    {id, revision} = register_legacy(token, %{statement: "Only rejected"})
    assert %{"status" => "rejected"} = value(token, "fact-reject", target(id, revision))

    reader = issue(owner, agent, ["fact-show"])
    assert tools(reader) == ["fact-show"]
    assert value(token, "fact-list") == []
    assert refusal(reader, "fact-show", %{id: id}) =~ "404 (not_found)"
    assert refusal(reader, "fact-show", %{id: id, include_revisions: false}) =~ "404 (not_found)"

    assert %{
             "fact_id" => ^id,
             "revisions" => [
               %{
                 "revision_id" => ^revision,
                 "status" => "rejected",
                 "summary" => summary_rejected
               }
             ]
           } = result = value(reader, "fact-show", %{id: id, include_revisions: true})

    assert summary_rejected =~ "Only rejected"

    refute Map.has_key?(result, "statement")
    refute Map.has_key?(result, "current_revision_id")
    refute Map.has_key?(result, "pending_revision_id")

    assert %{"current_revision_id" => nil, "pending_revision_id" => nil} =
             value(reader, "fact-show", %{id: id, include_revisions: true, page: "history"})

    assert_hidden(issue(owner, agent, ["fact-list"]), "fact-show", %{
      id: id,
      include_revisions: true
    })
  end

  test "rejects an over-budget encoded result rather than truncating it", %{token: token} do
    {id, rev} = register_legacy(token, %{evidence: String.duplicate("\"", 22_000)})
    assert value(token, "fact-confirm", review(id, rev, nil)) == decision(id, rev, "confirmed")
    assert Repo.get!(Fact, id).current_revision_id == rev
    assert {:ok, _} = Facts.list(%{view: "full"})
    assert refusal(token, "fact-list", %{view: "full"}) =~ "knowledge_result_too_large"
    assert [%{"revision_id" => ^rev}] = value(token, "fact-list")
  end

  defp decision(id, revision, status),
    do: %{"fact_id" => id, "revision_id" => revision, "status" => status}

  defp issue(owner, recipient, names) do
    assert {:ok, _, token} =
             MCPHelpers.issue(owner, recipient.id, Enum.map(names, &"tool:#{&1}"))

    token
  end

  defp register_legacy(token, overrides) do
    args =
      Map.merge(
        %{
          subject: "Subject",
          statement: "Original",
          applies_to: "Condition",
          request_id: "register"
        },
        overrides
      )

    audit = legacy_audit(token)

    assert {:ok, %{"fact_id" => id, "pending_revision_id" => rev}} =
             LegacyKnowledgeFixture.register(Facts, args, audit)

    assert {:ok, %{"fact_id" => ^id, "pending_revision_id" => ^rev}} =
             LegacyKnowledgeFixture.register(Facts, args, audit)

    assert [^rev] = changes(id, "created")
    {id, rev}
  end

  defp propose_legacy(token, id, base, key, fields) do
    input = Map.merge(fields, %{id: id, base_revision_id: base, request_id: key})

    assert {:ok, %{"revision_id" => rev}} =
             LegacyKnowledgeFixture.propose(Facts, input, legacy_audit(token))

    rev
  end

  defp legacy_audit(token) do
    assert {:ok, %{actor: actor}} = MCPCredentials.authenticate(token)
    %{actor_id: actor.id, channel: "mcp"}
  end

  defp target(id, rev), do: %{id: id, revision_id: rev}
  defp review(id, rev, base), do: Map.put(target(id, rev), :expected_current_revision_id, base)

  defp changes(id, change) do
    Repo.all(
      from(r in Receipt,
        where:
          fragment("?->>'fact_id' = ? AND ?->>'change' = ?", r.payload, ^id, r.payload, ^change),
        select: fragment("?->>'revision_id'", r.payload)
      )
    )
  end

  defp candidates(filters \\ %{}) do
    assert {:ok, rows} = Facts.list_candidates(filters)
    rows |> JSON.encode!() |> JSON.decode!()
  end

  defp tools(token) do
    assert %{"result" => %{"tools" => tools}} = rpc(token, "tools/list", %{})
    Enum.sort(Enum.map(tools, & &1["name"]))
  end

  defp value(token, name, arguments \\ %{}) do
    assert %{"result" => %{"structuredContent" => value, "content" => [%{"text" => text}]}} =
             call(token, name, arguments)

    assert JSON.decode!(text) == value
    value
  end

  defp refusal(token, name, arguments) do
    assert %{"result" => %{"isError" => true, "content" => [%{"text" => message}]}} =
             call(token, name, arguments)

    message
  end

  defp assert_hidden(token, name, args) do
    assert %{
             "error" => %{
               "code" => -32_602,
               "data" => %{"fastestmcp" => %{"code" => "not_found"}}
             }
           } =
             call(token, name, args)
  end

  defp assert_invalid(token, name, args) do
    case call(token, name, args) do
      %{"error" => %{"code" => -32_602}} ->
        :ok

      %{"result" => %{"isError" => true, "content" => [%{"text" => message}]}} ->
        assert message =~ "validation_error"
    end
  end

  defp call(token, name, arguments),
    do: rpc(token, "tools/call", %{name: name, arguments: arguments})

  defp rpc(token, method, params) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @version,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    body = %{jsonrpc: "2.0", id: 1, method: method, params: Map.put(params, "_meta", meta)}

    conn =
      if name = params[:name],
        do: put_req_header(build_conn(), "mcp-name", name),
        else: build_conn()

    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("mcp-protocol-version", @version)
    |> put_req_header("mcp-method", method)
    |> post("/mcp", JSON.encode!(body))
    |> json_response(200)
  end
end
