defmodule RintoPMOWeb.V1.CaseControllerTest do
  use RintoPMOWeb.ConnCase, async: false

  import Ecto.Query

  alias RintoPMO.Annotations.{Annotation, AnnotationReply}
  alias RintoPMO.Cases.Case
  alias RintoPMO.Documents.Document
  alias RintoPMO.Knowledge.{Facts, Habits, Manuscripts, RevisionWrites}
  alias RintoPMO.{LegacyKnowledgeFixture, Repo}

  test "deletion impact preserves each Habit ID across pages, dedicated/legacy sources, and mark states",
       %{conn: conn, current_actor: human} do
    id = register_case(conn)
    path = "/api/v1/cases/#{id}"
    agent = insert(:multica_agent)
    audit = %{actor_id: human.id, channel: "web"}

    {untitled, revision} = create_dedicated_habit(human, agent, "", 0)

    assert {:ok, _} =
             Habits.confirm(
               %{id: untitled, revision_id: revision, expected_current_revision_id: nil},
               audit
             )

    same_subject_ids =
      for i <- 1..19, do: elem(create_dedicated_habit(human, agent, "Same title", i), 0)

    assert {:ok, %{"habit_id" => legacy_same, "pending_revision_id" => _}} =
             LegacyKnowledgeFixture.register(
               Habits,
               %{
                 subject: "Same title",
                 statement: "Legacy habit statement",
                 request_id: UUIDv7.generate()
               },
               %{actor_id: agent.id, channel: "mcp"}
             )

    {pending_untitled, _} = create_dedicated_habit(human, agent, "   ", 21)
    expected = Enum.sort([untitled, pending_untitled, legacy_same | same_subject_ids])

    for habit_id <- expected do
      assert %{"changed" => true} =
               conn |> put(path <> "/habits/#{habit_id}") |> json_response(200)
    end

    version = assert_habit_impact(conn, path, false, expected, untitled, pending_untitled)

    assert %{"changed" => true} =
             conn
             |> put_req_header("idempotency-key", UUIDv7.generate())
             |> put(path <> "/pending-delete")
             |> json_response(200)

    refute assert_habit_impact(conn, path, true, expected, untitled, pending_untitled) == version
  end

  test "updated sort promotes an edited older case before pagination", %{conn: conn} do
    %{"id" => first, "revision_id" => rev} = register_case_receipt(conn)
    %{"id" => second} = register_case_receipt(conn)

    conn
    |> patch("/api/v1/cases/#{first}", %{base_revision_id: rev, title: "Edited case"})
    |> json_response(200)

    for path <- [
          "/api/v1/cases?sort=revision_desc&limit=1",
          "/api/v1/cases/search?q=case&sort=revision_desc&limit=1"
        ] do
      assert %{"total" => 2, "items" => [%{"id" => ^first, "updated_at" => at}]} =
               conn |> get(path) |> json_response(200)

      assert is_binary(at)

      assert %{"total" => 2, "items" => []} =
               conn |> get(path <> "&offset=2") |> json_response(200)

      assert %{"total" => 2, "items" => [%{"id" => ^second}]} =
               conn |> get(path <> "&offset=1") |> json_response(200)
    end
  end

  test "current editing scope and exact historical revisions cannot be mixed", %{conn: conn} do
    %{"id" => id, "revision_id" => first} = register_case_receipt(conn)
    current = "/api/v1/cases/#{id}"
    historical = current <> "/revisions/#{first}"

    assert %{"revision_id" => head} =
             conn
             |> patch(current, %{base_revision_id: first, title: "Updated case"})
             |> json_response(200)

    refute head == first

    assert %{"revision_id" => ^head, "blocks" => [%{"content" => "Case text."}]} =
             conn |> get(current <> "?scope=content") |> json_response(200)

    assert %{"revision_id" => ^first, "title" => "Case"} =
             conn |> get(historical) |> json_response(200)

    for invalid <- [
          historical <> "?scope=content",
          historical <> "?scope=content&scope=content",
          historical <> "?scope=future",
          current <> "?scope=content&revision_id=#{first}",
          current <> "?scope=content&scope=content",
          current <> "?scope=future",
          current <> "/revisions?scope=content"
        ] do
      assert %{"error" => "validation_error"} = conn |> get(invalid) |> json_response(422)
    end
  end

  test "Web revision show with include_cases=true returns unbounded single-snapshot detail and cases across states",
       %{conn: conn, current_actor: human} do
    agent = insert(:multica_agent)
    audit = %{actor_id: human.id, channel: "web"}
    big_knowledge = String.duplicate("知识正文🙂", 4_000) <> "终"
    big_case = String.duplicate("案例正文🙂", 4_000) <> "尾"
    assert byte_size(big_knowledge) > 24_576
    assert byte_size(big_case) > 24_576

    %{"id" => case_id, "revision_id" => case_rev} =
      conn
      |> post("/api/v1/cases", %{
        request_id: UUIDv7.generate(),
        title: "Large Case",
        markdown: big_case
      })
      |> json_response(201)

    {fact_id, rev_a} = create_dedicated_fact(human, agent, "Big Fact", big_knowledge)

    assert %{"changed" => true} =
             conn |> put("/api/v1/cases/#{case_id}/facts/#{fact_id}") |> json_response(200)

    base = "/api/v1/facts/#{fact_id}/revisions/#{rev_a}"

    # Pending candidate: include_cases=true bypasses 24 KiB inline cap and attaches cases + pointers.
    assert %{
             "data" => %{
               "id" => ^fact_id,
               "revision_id" => ^rev_a,
               "content_source" => "dedicated",
               "classification" => "current_pending",
               "current_revision_id" => nil,
               "pending_revision_id" => ^rev_a,
               "archived_at" => nil,
               "reviewable" => true,
               "blocks" => [%{"role" => "title", "content" => "Big Fact"} | body_blocks],
               "cases" => [
                 %{
                   "id" => ^case_id,
                   "revision_id" => ^case_rev,
                   "title" => "Large Case",
                   "markdown" => ^big_case,
                   "pending_delete" => false
                 }
               ]
             }
           } = conn |> get(base <> "?include_cases=true") |> json_response(200)

    assert Enum.map_join(body_blocks, & &1["content"]) == big_knowledge

    # Without include_cases=true, preserves RINTO-22 24 KiB inline cap and returns no cases.
    assert %{"error" => "knowledge_result_too_large"} = conn |> get(base) |> json_response(422)

    assert %{"data" => %{"fragments" => [_ | _]} = page_data} =
             conn |> get(base <> "?page=content") |> json_response(200)

    refute Map.has_key?(page_data, "cases")

    # Mutually exclusive / invalid include_cases queries are rejected with 400.
    for invalid <- [
          base <> "?include_cases=false",
          base <> "?include_cases=",
          base <> "?include_cases=true&include_cases=true",
          base <> "?include_cases=true&page=content",
          base <> "?include_cases=true&cursor=abc"
        ] do
      assert conn |> get(invalid) |> json_response(400)
    end

    # Confirm and archive: archived read-only revision still returns cases and archived_at.
    assert {:ok, _} =
             Facts.confirm(
               %{id: fact_id, revision_id: rev_a, expected_current_revision_id: nil},
               audit
             )

    assert %{"detail" => _} =
             lib =
             conn |> get("/api/v1/knowledge-library?tab=fact&id=#{fact_id}") |> json_response(200)

    refute Map.has_key?(lib, "cases")

    assert {:ok, _} = RevisionWrites.archive(:fact, %{ids: [fact_id]}, audit)

    assert %{
             "data" => %{
               "revision_id" => ^rev_a,
               "archived_at" => archived_at,
               "reviewable" => false,
               "cases" => [%{"id" => ^case_id, "markdown" => ^big_case}]
             }
           } = conn |> get(base <> "?include_cases=true") |> json_response(200)

    assert is_binary(archived_at)

    # Corrupted dedicated Fact blocks (missing title block) fail closed with HTTP 503
    # case_content_unavailable on Case detail and deletion-impact (for active linked target).
    {active_fact_id, active_rev} =
      create_dedicated_fact(human, agent, "Active Fact", "Active body")

    assert {:ok, _} =
             Facts.confirm(
               %{id: active_fact_id, revision_id: active_rev, expected_current_revision_id: nil},
               audit
             )

    assert %{"changed" => true} =
             conn |> put("/api/v1/cases/#{case_id}/facts/#{active_fact_id}") |> json_response(200)

    doc_rev_id = Repo.get!(RintoPMO.Knowledge.FactRevision, active_rev).document_revision_id

    Repo.delete_all(
      from(b in RintoPMO.Documents.DocumentBlock,
        where: b.revision_id == ^doc_rev_id and b.position == 0
      )
    )

    assert %{"error" => "case_content_unavailable"} =
             conn |> get("/api/v1/cases/#{case_id}") |> json_response(503)

    assert %{"error" => "case_content_unavailable"} =
             conn |> get("/api/v1/cases/#{case_id}/deletion-impact") |> json_response(503)
  end

  test "case hard deletion includes annotations, replies, and attachment references in impact and deletes cleanly",
       %{conn: conn, current_actor: human} do
    receipt = register_case_receipt(conn)
    id = receipt["id"]
    refute Map.has_key?(receipt, "content_document_id")
    refute Map.has_key?(receipt, "document_revision_id")

    detail = conn |> get("/api/v1/cases/#{id}") |> json_response(200)
    doc_id = detail["content_document_id"]
    rev_id = detail["document_revision_id"]
    assert is_binary(doc_id) and rev_id == receipt["revision_id"]

    # List & search never expose physical IDs
    %{"items" => [listed]} = conn |> get("/api/v1/cases") |> json_response(200)
    refute Map.has_key?(listed, "content_document_id")
    refute Map.has_key?(listed, "document_revision_id")

    # Create annotation with dedicated attachment + reply
    file =
      insert(:attachment,
        actor: human,
        provenance: :legacy_shared,
        width: nil,
        height: nil,
        checksum: nil
      )

    notes = "/api/v1/documents/#{doc_id}/revisions/#{rev_id}/annotations"

    %{"data" => %{"id" => ann_id}} =
      conn
      |> post(notes, %{content: "Note with [file](rinto://attachment/#{file.id})"})
      |> json_response(201)

    %{"data" => %{"id" => _reply1}} =
      conn
      |> post("#{notes}/#{ann_id}/replies", %{content: "First reply"})
      |> json_response(201)

    impact1 = conn |> get("/api/v1/cases/#{id}/deletion-impact") |> json_response(200)
    refute Map.has_key?(impact1, "content_document_id")

    assert %{
             "annotations" => 1,
             "annotation_replies" => 1,
             "attachment_references" => 1
           } = impact1["counts"]

    # Adding another reply invalidates the previous impact_version
    %{"data" => %{"id" => _reply2}} =
      conn
      |> post("#{notes}/#{ann_id}/replies", %{content: "Second reply"})
      |> json_response(201)

    assert %{"error" => "case_impact_changed"} =
             conn
             |> delete("/api/v1/cases/#{id}?expected_impact=#{impact1["impact_version"]}")
             |> json_response(409)

    impact2 = conn |> get("/api/v1/cases/#{id}/deletion-impact") |> json_response(200)
    assert impact2["counts"]["annotation_replies"] == 2
    assert impact2["impact_version"] != impact1["impact_version"]

    assert conn
           |> delete("/api/v1/cases/#{id}?expected_impact=#{impact2["impact_version"]}")
           |> response(204) == ""

    raw_doc_id = Ecto.UUID.dump!(doc_id)

    refute Repo.exists?(
             from(x in "dedicated_attachment_references", where: x.document_id == ^raw_doc_id)
           )

    refute Repo.exists?(from(a in Annotation, where: a.document_id == ^doc_id))
    refute Repo.exists?(from(r in AnnotationReply, where: r.annotation_id == ^ann_id))
    refute Repo.get(Case, id)
    refute Repo.get(Document, doc_id)
  end

  defp create_dedicated_habit(human, agent, title, index) do
    {:ok, credential, _} = RintoPMOWeb.MCPHelpers.issue(human, agent.id, ["tool:habit-register"])
    caller = {:mcp, agent.id, credential.id, MapSet.new(["tool:habit-register"])}

    assert {:ok, %{"id" => id, "revision_id" => revision}} =
             Manuscripts.register(caller, :habit, %{
               "title" => title,
               "markdown" => "Synthetic habit #{index}",
               "request_id" => UUIDv7.generate()
             })

    {id, revision}
  end

  defp create_dedicated_fact(human, agent, title, markdown) do
    {:ok, credential, _} = RintoPMOWeb.MCPHelpers.issue(human, agent.id, ["tool:fact-register"])
    caller = {:mcp, agent.id, credential.id, MapSet.new(["tool:fact-register"])}

    assert {:ok, %{"id" => id, "revision_id" => revision}} =
             Manuscripts.register(caller, :fact, %{
               "title" => title,
               "markdown" => markdown,
               "request_id" => UUIDv7.generate()
             })

    {id, revision}
  end

  defp assert_habit_impact(conn, path, marked?, expected, confirmed, pending) do
    endpoint = path <> "/deletion-impact"

    assert %{
             "id" => id,
             "pending_delete" => ^marked?,
             "impact_version" => version,
             "counts" => %{"habits" => 22},
             "groups" => %{"habits" => %{"items" => first, "next_cursor" => cursor}}
           } = conn |> get(endpoint) |> json_response(200)

    query = URI.encode_query(%{group: "habits", expected_impact: version, cursor: cursor})

    assert %{
             "id" => ^id,
             "group" => "habits",
             "impact_version" => ^version,
             "items" => last,
             "next_cursor" => nil
           } = conn |> get(endpoint <> "?" <> query) |> json_response(200)

    assert length(first) == 20
    assert length(last) == 2
    all = first ++ last
    assert Enum.map(all, & &1["id"]) == expected

    assert %{"id" => ^confirmed, "subject" => nil, "status" => "confirmed"} =
             Enum.find(all, &(&1["id"] == confirmed))

    assert %{"id" => ^pending, "subject" => nil, "status" => "pending"} =
             Enum.find(all, &(&1["id"] == pending))

    assert Enum.count(all, &(&1["subject"] == "Same title")) == 20
    version
  end

  defp register_case(conn), do: register_case_receipt(conn)["id"]

  defp register_case_receipt(conn) do
    conn
    |> post("/api/v1/cases", %{
      request_id: UUIDv7.generate(),
      title: "Case",
      markdown: "Case text."
    })
    |> json_response(201)
  end
end
