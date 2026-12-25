defmodule RintoPMOWeb.V1.KnowledgeManuscriptsTest do
  use RintoPMOWeb.ConnCase, async: true

  import Ecto.Query
  alias RintoPMO.{AIMock, Attachments, AttachmentsMock}
  alias RintoPMO.Attachments.Storage
  alias RintoPMO.Documents.{Chunk, ChunkIndexState, Document, DocumentRevision, RevisionEvent}
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Fact, FactRevision, Facts, Manuscripts, RevisionWrites}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Repo
  alias RintoPMOWeb.MCP.FixtureServer
  alias RintoPMOWeb.MCPHelpers

  setup context do
    agent = insert(:multica_agent)
    grants = ~w(tool:fact-register tool:habit-register)
    assert {:ok, grant, _token} = MCPHelpers.issue(context.current_actor, agent.id, grants)

    {:ok,
     caller: {:mcp, agent.id, grant.id, MapSet.new(grants)}, conn: authenticate(build_conn())}
  end

  test "dedicated Fact replacement separates the business base from the physical parent", c do
    assert {:ok, %{"id" => id, "revision_id" => a}} = register(c, :fact, "期限", "正式正文", "first")
    assert Repo.get!(Fact, id).content_source == :dedicated

    assert %FactRevision{statement: nil, subject: nil, document_revision_id: va} =
             Repo.get!(FactRevision, a)

    assert %Document{is_native: false} = Repo.get!(Document, Repo.get!(Fact, id).document_id)

    assert %{"error" => "not_found"} =
             c.conn |> get("/api/v1/knowledge-library?tab=fact&id=#{id}") |> json_response(404)

    assert %{
             "projection" => "management",
             "records" => [%{"id" => ^id, "pending_revision_id" => ^a}]
           } =
             c.conn
             |> get("/api/v1/knowledge-library?tab=fact&projection=management")
             |> json_response(200)

    assert %{"status" => "confirmed"} = confirm(c, id, a, nil)

    assert %{"detail" => detail} =
             c.conn |> get("/api/v1/knowledge-library?tab=fact&id=#{id}") |> json_response(200)

    assert detail["revision_id"] == a
    refute Map.has_key?(detail, "pending_revision_id")
    refute Map.has_key?(detail, "revisions")

    path = "/api/v1/facts/#{id}/revisions"

    assert %{"data" => %{"revision_id" => b}} =
             c.conn |> post(path, proposal(a, nil, "B", "待审正文")) |> json_response(201)

    assert Repo.get!(Fact, id).pending_revision_id == b
    vb = Repo.get!(FactRevision, b).document_revision_id
    assert Repo.get!(DocumentRevision, vb).parent_id == va

    payload = proposal(a, b, "C", "甲🙂甲🙂")

    assert %{
             "data" => %{
               "canonical" => %{"markdown" => "甲🙂甲🙂"},
               "from_current" => from_a,
               "from_pending" => from_b
             }
           } =
             c.conn |> post(path <> "/preview", payload) |> json_response(200)

    assert from_a["revision_id"] == a and from_b["revision_id"] == b
    assert reconstruct(from_a["markdown_diff"], "remove") == "正式正文"
    assert reconstruct(from_b["markdown_diff"], "remove") == "待审正文"
    assert reconstruct(from_a["markdown_diff"], "add") == "甲🙂甲🙂"
    assert reconstruct(from_b["markdown_diff"], "add") == "甲🙂甲🙂"
    assert Repo.aggregate(FactRevision, :count) == 2

    assert %{"error" => "fact_revision_conflict", "details" => %{}} =
             c.conn
             |> post(path, %{payload | expected_pending_revision_id: nil})
             |> json_response(409)

    assert %{"error" => "validation_error"} =
             c.conn
             |> post(path, Map.delete(payload, :expected_pending_revision_id))
             |> json_response(422)

    assert %{"data" => %{"revision_id" => version_c}} =
             c.conn |> post(path, payload) |> json_response(201)

    assert %FactRevision{base_revision_id: ^a, document_revision_id: vc} =
             Repo.get!(FactRevision, version_c)

    assert Repo.get!(DocumentRevision, vc).parent_id == vb
    assert %{current_revision_id: ^a, pending_revision_id: ^version_c} = Repo.get!(Fact, id)

    assert %{"data" => %{"result" => "replayed", "revision_id" => ^version_c}} =
             c.conn |> post(path, payload) |> json_response(200)

    assert %{"data" => %{"classification" => "superseded"}} =
             c.conn |> get(path <> "/#{b}") |> json_response(200)

    assert %{"data" => %{"fragments" => parts, "next_cursor" => nil}} =
             c.conn |> get(path <> "/#{version_c}?page=content") |> json_response(200)

    assert Enum.any?(
             parts,
             &match?(
               %{"position" => 1, "start_byte" => 0, "end_byte" => 14, "text" => "甲🙂甲🙂"},
               &1
             )
           )

    assert Repo.aggregate(FactRevision, :count) == 3

    assert %{"data" => %{"items" => [%{"revision_id" => ^a}]}} =
             c.conn
             |> get("/api/v1/business-search?" <> URI.encode_query(q: "期限", sources: "fact"))
             |> json_response(200)

    assert %{
             "data" => %{
               "content_document_id" => fact_doc_id,
               "document_revision_id" => version_c_phys,
               "blocks" => [_, %{"block_id" => logical}]
             }
           } =
             c.conn |> get(path <> "/#{version_c}") |> json_response(200)

    assert %{"data" => %{"document_revision_id" => a_phys}} =
             c.conn |> get(path <> "/#{a}") |> json_response(200)

    assert %{"error" => "not_found"} =
             c.conn |> get(path <> "/#{version_c}/annotations") |> json_response(404)

    notes = "/api/v1/documents/#{fact_doc_id}/revisions/#{version_c_phys}/annotations"

    assert %{
             "data" => %{
               "selected_text" => "甲🙂",
               "id" => root,
               "revision_id" => ^version_c_phys
             }
           } =
             c.conn
             |> post(notes, %{
               content: "第二处",
               block_id: logical,
               selection: %{start: 7, end: 14, quote: "甲🙂"}
             })
             |> json_response(201)

    assert %{"data" => %{"annotation_id" => ^root, "content" => "收到"}} =
             c.conn |> post(notes <> "/#{root}/replies", %{content: "收到"}) |> json_response(201)

    assert %{"error" => "not_found"} =
             c.conn
             |> get("/api/v1/documents/#{fact_doc_id}/revisions/#{a_phys}/annotations/#{root}")
             |> json_response(404)

    assert %{current_revision_id: ^a, pending_revision_id: ^version_c} = Repo.get!(Fact, id)
    assert Repo.aggregate(FactRevision, :count) == 3
  end

  for type <- [:fact, :habit] do
    test "#{type} proposal retries share a key across REST and MCP", c do
      type = unquote(type)
      {:ok, %{"id" => id, "revision_id" => a}} = register(c, type, "A", "Approved", "first")

      assert {:ok, _} =
               RevisionWrites.confirm(
                 type,
                 %{id: id, revision_id: a, expected_current_revision_id: nil},
                 %{channel: "http_api", actor_id: c.current_actor.id}
               )

      variant = String.upcase(id)
      path = "/api/v1/#{type}s/#{id}/revisions"
      variant_path = "/api/v1/#{type}s/#{variant}/revisions"
      original = proposal(a, nil, "one-correction", "Pending")

      assert %{"data" => %{"revision_id" => b} = submitted} =
               c.conn |> post(path, original) |> json_response(201)

      tables = [FactRevision, DocumentRevision, RevisionEvent, Receipt]
      counts = Enum.map(tables, &Repo.aggregate(&1, :count))
      replay = Map.put(submitted, "result", "replayed")

      assert %{"data" => ^replay} = c.conn |> post(variant_path, original) |> json_response(200)

      changed = %{original | markdown: "Another draft", expected_pending_revision_id: b}

      assert %{"error" => "request_id_conflict", "details" => %{}} =
               c.conn |> post(variant_path, changed) |> json_response(409)

      tool = "#{type}-propose_correction"
      keys = ["tool:" <> tool, "tool:#{type}-show"]

      input =
        Map.new(Map.put(original, :id, variant), fn {key, value} -> {to_string(key), value} end)

      assert {:ok, _, same} = MCPHelpers.issue(c.current_actor, c.current_actor.id, keys)

      assert {:ok, ^replay} =
               MCPHelpers.call(FixtureServer, tool, input, %{"authorization" => "Bearer " <> same})

      assert {:ok, _, other} = MCPHelpers.issue(c.current_actor, insert(:multica_agent).id, keys)

      refused =
        MCPHelpers.call(FixtureServer, tool, input, %{"authorization" => "Bearer " <> other})

      assert MCPHelpers.refusal!(refused) =~ "request_id_conflict"

      assert %{current_revision_id: ^a, pending_revision_id: ^b} = Repo.get!(Fact, id)
      assert Enum.map(tables, &Repo.aggregate(&1, :count)) == counts
    end
  end

  test "source bindings reject cross-object and legacy revisions on dedicated records", c do
    {:ok, %{"id" => first, "revision_id" => revision}} = register(c, :habit, "", "初稿", "a")
    {:ok, %{"id" => second}} = register(c, :habit, "", "其他正文", "b")
    f = Repo.get!(Fact, first)
    other = Repo.get!(Fact, second)
    rev = Repo.get!(FactRevision, revision)

    assert {:error, %Postgrex.Error{postgres: %{constraint: "facts_content_binding_immutable"}}} =
             Repo.query(
               "UPDATE facts SET document_id=$2 WHERE id=$1",
               Enum.map([first, other.document_id], &Ecto.UUID.dump!/1),
               mode: :savepoint
             )

    assert {:error,
            %Postgrex.Error{postgres: %{constraint: "fact_revisions_content_binding_immutable"}}} =
             Repo.query(
               "UPDATE fact_revisions SET content_document_id=$2 WHERE id=$1",
               Enum.map([revision, other.document_id], &Ecto.UUID.dump!/1),
               mode: :savepoint
             )

    assert rev.content_document_id == f.document_id

    path = "/api/v1/habits/#{first}/revisions"

    assert %{"error" => "habit_revision_conflict"} =
             c.conn
             |> post(path, proposal(nil, revision, "replace", "First pending is not writable"))
             |> json_response(409)

    assert {:ok, _} =
             RevisionWrites.reject(:habit, %{id: first, revision_id: revision}, %{
               channel: "http_api",
               actor_id: c.current_actor.id
             })

    assert %{
             "detail" => %{
               "can_resubmit" => true,
               "current_revision_id" => nil,
               "pending_revision_id" => nil
             }
           } =
             c.conn
             |> get("/api/v1/knowledge-library?tab=habit&id=#{first}&projection=management")
             |> json_response(200)

    assert %{"data" => %{"content_seq" => 2}} =
             c.conn
             |> post(path, proposal(nil, nil, "resubmit", "Fresh full text"))
             |> json_response(201)

    events = from(e in Receipt, where: e.type == "habit.revision_proposed")
    assert Repo.aggregate(events, :count) == 3
  end

  test "knowledge attachments can only be downloaded from the exact referencing location", c do
    file =
      insert(:attachment,
        actor: c.current_actor,
        provenance: :legacy_shared,
        width: nil,
        height: nil,
        checksum: nil
      )

    {:ok, %{"id" => id, "revision_id" => revision}} =
      register(c, :fact, "", "No attachment here", "attachment")

    assert %{
             "data" => %{
               "content_document_id" => fact_doc_id,
               "document_revision_id" => phys_rev_id
             }
           } =
             c.conn |> get("/api/v1/facts/#{id}/revisions/#{revision}") |> json_response(200)

    exact = "/api/v1/documents/#{fact_doc_id}/revisions/#{phys_rev_id}"
    thread = exact <> "/annotations"
    link = "[download](rinto://attachment/#{file.id})"

    assert %{"data" => %{"id" => root}} =
             c.conn |> post(thread, %{content: "Root without attachment"}) |> json_response(201)

    assert %{"data" => %{"id" => reply}} =
             c.conn |> post(thread <> "/#{root}/replies", %{content: link}) |> json_response(201)

    suffix = "/attachments/#{file.id}/content"

    for wrong <- [
          exact,
          thread <> "/#{root}",
          "/api/v1/facts/#{id}/revisions/#{revision}",
          "/api/v1/habits/#{id}/revisions/#{revision}"
        ] do
      assert %{"error" => "not_found"} = c.conn |> get(wrong <> suffix) |> json_response(404)
    end

    Req.Test.stub(Storage, fn conn ->
      assert conn.method == "GET"
      Plug.Conn.send_resp(conn, 200, "synthetic bytes")
    end)

    stub_with(AttachmentsMock, Attachments)
    download = get(c.conn, thread <> "/#{root}/replies/#{reply}" <> suffix)
    assert response(download, 200) == "synthetic bytes"
    assert get_resp_header(download, "cache-control") == ["no-store"]
  end

  test "a fixed Habit content sequence resolves the confirmed snapshot rather than the new head",
       c do
    {:ok, %{"id" => habit, "revision_id" => first}} = register(c, :habit, "H1", "Fixed", "h1")
    audit = %{channel: "http_api", actor_id: c.current_actor.id}

    assert {:ok, _} =
             RevisionWrites.confirm(
               :habit,
               %{id: habit, revision_id: first, expected_current_revision_id: nil},
               audit
             )

    path = "/api/v1/habits/#{habit}/revisions"

    assert %{"data" => %{"revision_id" => second, "content_seq" => 2}} =
             c.conn |> post(path, proposal(first, nil, "h2", "Revised")) |> json_response(201)

    assert {:ok, _} =
             RevisionWrites.confirm(
               :habit,
               %{id: habit, revision_id: second, expected_current_revision_id: first},
               audit
             )

    assert %{
             "data" => %{
               "current_revision_id" => ^second,
               "revisions" => [%{"revision_id" => ^first, "content_seq" => 1}]
             }
           } =
             c.conn |> get(path <> "?content_seq=1") |> json_response(200)

    assert %{"data" => %{"blocks" => [_, %{"content" => "Fixed"}]}} =
             c.conn |> get(path <> "/#{first}") |> json_response(200)

    assert %{"data" => %{"content_seq" => 3}} =
             c.conn |> post(path, proposal(second, nil, "h3", "Pending")) |> json_response(201)

    assert %{"error" => "not_found"} =
             c.conn |> get(path <> "?content_seq=3") |> json_response(404)
  end

  test "database cutover fences legacy inserts and dedicated records support exploration and proposals",
       c do
    audit = %{actor_id: insert(:multica_agent).id, channel: "mcp"}

    assert {:ok, %{"fact_id" => id, "pending_revision_id" => old}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{subject: "Old", statement: "Frozen", request_id: "pre-cutover"},
               audit
             )

    insert_old =
      "INSERT INTO facts (id, type, actor_id, registered_at, registered_via) VALUES (gen_random_uuid(), 'fact', $1, now(), '{}')"

    assert {:error, %Postgrex.Error{postgres: %{constraint: "facts_content_source_check"}}} =
             Repo.query(insert_old, [Ecto.UUID.dump!(audit.actor_id)], mode: :savepoint)

    insert_revision =
      "INSERT INTO fact_revisions (id, fact_id, subject, statement, proposed_at, proposed_via) VALUES (gen_random_uuid(), $1, 'old', 'write', now(), '{}')"

    assert {:error,
            %Postgrex.Error{postgres: %{constraint: "fact_revisions_dedicated_content_required"}}} =
             Repo.query(insert_revision, [Ecto.UUID.dump!(id)], mode: :savepoint)

    assert {:ok, %{"exploration_request_id" => request}} =
             Facts.request_exploration(
               %{
                 id: id,
                 revision_id: old,
                 request_id: "original-exploration",
                 question: "Check source"
               },
               audit
             )

    assert %{"status" => "confirmed"} = confirm(c, id, old, nil)
    path = "/api/v1/facts/#{id}/revisions"

    assert {:error, :validation_error, %{markdown: _}} =
             Facts.complete_exploration(
               %{exploration_request_id: request, evidence: "Follow-up evidence"},
               audit
             )

    assert %{"data" => %{"revision_id" => completed_rev}} =
             c.conn
             |> post(path, proposal(old, nil, "dedicated-proposal", "Updated body"))
             |> json_response(201)

    assert %{"data" => %{"revision_id" => ^old, "blocks" => [_, %{"content" => "Frozen"}]}} =
             c.conn |> get(path <> "/#{old}") |> json_response(200)

    assert %{current_revision_id: ^old, pending_revision_id: ^completed_rev} = Repo.get!(Fact, id)
    assert Repo.aggregate(FactRevision, :count) == 2
  end

  test "semantic recall waits for dedicated versions to be ready and reranks them together",
       c do
    {:ok, %{"id" => id, "revision_id" => selected}} =
      register(c, :fact, "", "Dedicated current", "semantic")

    assert %{"status" => "confirmed"} = confirm(c, id, selected, nil)
    vector = [1.0 | List.duplicate(0.0, 1023)]
    expect(AIMock, :embed_query, 1, fn "term" -> {:ok, vector} end)
    assert {:error, :fact_index_updating} = Facts.list(%{q: "term"})

    audit = %{actor_id: insert(:multica_agent).id, channel: "mcp"}

    assert {:ok, %{"fact_id" => other, "pending_revision_id" => earlier}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{subject: "Legacy", statement: "Approved", request_id: "legacy"},
               audit
             )

    assert %{"status" => "confirmed"} = confirm(c, other, earlier, nil)

    encoded = Pgvector.new(vector)

    for rev_id <- [selected, earlier] do
      physical = Repo.get!(FactRevision, rev_id).document_revision_id

      Repo.update_all(from(ch in Chunk, where: ch.revision_id == ^physical),
        set: [embedding: encoded]
      )

      Repo.update_all(from(s in ChunkIndexState, where: s.revision_id == ^physical),
        set: [state: :ready]
      )
    end

    expect(AIMock, :rerank, fn "term", texts ->
      sel_idx = Enum.find_index(texts, &(&1 == "Dedicated current"))
      other_idx = Enum.find_index(texts, &(&1 == "Approved"))
      assert is_integer(sel_idx) and is_integer(other_idx)
      {:ok, [%{index: sel_idx, score: 0.9}, %{index: other_idx, score: 0.6}]}
    end)

    assert {:ok, [first, second]} = Facts.list(%{q: "term", limit: 2})
    assert %{revision_id: ^selected, summary: "Dedicated current"} = first
    assert %{revision_id: ^earlier, summary: "Approved"} = second
  end

  defp register(c, type, title, markdown, key),
    do: Manuscripts.register(c.caller, type, %{title: title, markdown: markdown, request_id: key})

  defp proposal(a, b, key, markdown),
    do: %{
      base_revision_id: a,
      expected_pending_revision_id: b,
      title: "期限",
      markdown: markdown,
      request_id: key
    }

  defp confirm(c, id, revision, base) do
    c.conn
    |> post("/api/v1/facts/#{id}/confirm", %{
      revision_id: revision,
      expected_current_revision_id: base
    })
    |> json_response(200)
  end

  defp reconstruct(diff, side) do
    diff |> Enum.filter(&(&1["op"] in ["equal", side])) |> Enum.map_join(& &1["text"])
  end
end
