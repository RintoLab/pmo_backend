defmodule RintoPMOWeb.BodyReferenceWritesTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.{Annotations, AnnotationsMock, Documents, DocumentsMock}
  alias RintoPMO.Knowledge.{Facts, HabitManagement, Skills}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  @origin "https://pmo.example.test:8443"

  setup %{human_actor: human} do
    {:ok, doc} =
      Documents.create_document(%{
        actor_id: human.id,
        title: "D",
        markdown: "The exact block B"
      })

    [block] = doc.latest_revision.blocks
    stable = "#{@origin}/r/block/#{block.block_id}"
    current = "#{@origin}/documents/#{doc.id}?block=#{block.block_id}"
    uri = "rinto://block/#{block.block_id}"

    {:ok,
     doc: doc,
     stable: stable,
     current: current,
     stable_body: body(stable, stable),
     current_body: body(current, stable),
     expected: "[**作者标签**](#{uri} '标题')\n\nPasted: [#{uri}](#{uri})\n\n" <> untouched(stable),
     web: authenticate(build_conn())}
  end

  test "historical Fact snapshots preserve the normalized text the original writer stored",
       t do
    first = t.expected
    second = "Revised\n\n" <> t.expected

    assert {:ok, %{"fact_id" => id, "pending_revision_id" => revision}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{
                 subject: "Deployment",
                 statement: t.stable_body,
                 evidence: t.current_body,
                 request_id: "fact"
               },
               legacy_audit()
             )

    assert {:ok, %{current: nil, pending: [%{statement: ^first, evidence: ^first}]}} =
             Facts.management_show(%{id: id})

    assert %{"status" => "confirmed"} =
             t.web
             |> post("/api/v1/facts/#{id}/confirm", %{
               revision_id: revision,
               expected_current_revision_id: nil
             })
             |> json_response(200)

    correction = %{
      id: id,
      base_revision_id: revision,
      statement: "Revised\n\n" <> t.current_body,
      evidence: "Revised\n\n" <> t.stable_body,
      request_id: "correction"
    }

    assert {:ok, %{"revision_id" => next}} =
             LegacyKnowledgeFixture.propose(Facts, correction, legacy_audit())

    assert {:ok,
            %{
              current: %{id: ^revision, statement: ^first},
              pending: [%{id: ^next, statement: ^second, evidence: ^second}]
            }} = Facts.management_show(%{id: id})

    equivalent = %{
      correction
      | statement: second,
        evidence: second,
        request_id: "same"
    }

    assert {:ok, %{"revision_id" => ^next, "status" => "unchanged"}} =
             LegacyKnowledgeFixture.propose(Facts, equivalent, legacy_audit())
  end

  test "Habit normalizes its body, not the original source/reference URL", t do
    audit = %{actor_id: t.current_actor.id, channel: "mcp"}
    expected = t.expected
    raw_url = t.stable

    assert {:ok, %{"habit_id" => id}} =
             LegacyKnowledgeFixture.register(
               HabitManagement,
               %{
                 body: t.stable_body,
                 reference: raw_url,
                 source: nil,
                 request_id: "habit"
               },
               audit
             )

    assert {:ok, %{body: ^expected, reference: ^raw_url, content_seq: 1}} =
             HabitManagement.show(id, :latest)

    assert {:ok, %{status: "confirmed"}} =
             HabitManagement.confirm(%{id: id, expected_content_seq: 1}, audit)

    angle_body = String.replace(t.current_body, "Pasted: #{t.current}", "Pasted: <#{t.current}>")
    args = %{id: id, expected_content_seq: 1, body: angle_body}

    assert {:ok, %{content_seq: 1, confirmed: true}} =
             LegacyKnowledgeFixture.update(HabitManagement, args, audit)

    updated = "Updated\n\n" <> expected

    assert {:ok, %{content_seq: 2}} =
             LegacyKnowledgeFixture.update(
               HabitManagement,
               %{args | body: "Updated\n\n" <> t.current_body},
               audit
             )

    assert {:ok, %{body: ^updated, reference: ^raw_url, content_seq: 2}} =
             HabitManagement.show(id, :latest)
  end

  test "Skill uses the stored body for artifact identity on submit and update", t do
    audit = %{actor_id: t.current_actor.id, channel: "mcp"}
    expected = t.expected
    raw_update = "Updated\n\n" <> t.current_body
    expected_update = "Updated\n\n" <> expected
    body = %{name: "Checks", body: t.stable_body, sources: []}

    assert {:ok, %{"skill_id" => id}} =
             Skills.submit(Map.put(body, :request_id, "skill"), audit)

    assert {:ok, %{"skill_id" => ^id}} =
             Skills.submit(Map.merge(body, %{request_id: "same", body: t.current_body}), audit)

    assert {:ok, %{body: ^expected}} =
             Skills.show(id, true)

    body = Map.merge(body, %{id: id, expected_content_seq: 1, body: raw_update})
    assert {:ok, %{content_seq: 2}} = Skills.update(body, audit)

    assert {:ok, %{body: ^expected_update}} =
             Skills.show(id, true)
  end

  test "draft-book snapshots have the same Markdown whether saved through REST or MCP", t do
    expected = t.expected
    edited = "Updated\n\n" <> expected

    assert %{"data" => %{"id" => book}} =
             t.web
             |> post("/api/v1/worksets", %{title: "Draft book", description: t.current_body})
             |> json_response(201)

    path = "/api/v1/worksets/#{book}"
    assert %{"data" => %{"description" => ^expected}} = t.web |> get(path) |> json_response(200)

    assert {:ok, %{"description" => ^edited}} =
             call(All, "draft_book-update", %{
               "draft_book_id" => book,
               "description" => "Updated\n\n" <> t.stable_body
             })

    assert %{"error" => "content_preview_required", "details" => %{"markdown" => ^expected}} =
             t.web
             |> post(path <> "/documents", %{title: "REST", markdown: t.stable_body})
             |> json_response(422)

    create = %{"draft_book_id" => book, "title" => "MCP", "markdown" => t.current_body}

    assert {:ok,
            %FastestMCP.Tools.Result{
              is_error: true,
              structured_content: %{code: :content_preview_required, markdown: ^expected}
            }} =
             call(All, "draft_book-document_create", create)

    assert %{"data" => []} = t.web |> get(path <> "/documents") |> json_response(200)

    assert %{"data" => %{"id" => rest}} =
             t.web
             |> post(path <> "/documents", %{title: "REST", markdown: expected})
             |> json_response(201)

    assert {:ok, %{"id" => mcp}} =
             call(All, "draft_book-document_create", %{create | "markdown" => expected})

    update = %{
      "draft_book_id" => book,
      "document_id" => rest,
      "base_version" => 1,
      "markdown" => "Updated\n\n" <> t.current_body
    }

    assert {:ok,
            %FastestMCP.Tools.Result{
              is_error: true,
              structured_content: %{code: :content_preview_required, markdown: ^edited}
            }} =
             call(All, "draft_book-document_update", update)

    assert {:ok, %{"version" => 2}} =
             call(All, "draft_book-document_update", %{update | "markdown" => edited})

    assert %{"error" => "content_preview_required", "details" => %{"markdown" => ^edited}} =
             t.web
             |> patch(path <> "/documents/#{mcp}", %{
               base_version: 1,
               markdown: "Updated\n\n" <> t.stable_body
             })
             |> json_response(422)

    assert %{"data" => %{"version" => 2}} =
             t.web
             |> patch(path <> "/documents/#{mcp}", %{base_version: 1, markdown: edited})
             |> json_response(200)

    for id <- [rest, mcp] do
      document = path <> "/documents/#{id}"
      assert %{"data" => %{"markdown" => ^edited}} = t.web |> get(document) |> json_response(200)

      assert %{"data" => [%{"id" => v2}, %{"id" => v1}]} =
               t.web |> get(document <> "/revisions") |> json_response(200)

      assert %{"data" => %{"markdown" => ^expected}} =
               t.web |> get(document <> "/revisions/#{v1}") |> json_response(200)

      assert %{"data" => %{"markdown" => ^edited}} =
               t.web |> get(document <> "/revisions/#{v2}") |> json_response(200)
    end
  end

  test "requirement description is normalized from both REST and MCP", t do
    expected = t.expected
    stub(DocumentsMock, :list_documents, &Documents.list_documents/1)

    assert %{"error" => "content_preview_required", "details" => %{"markdown" => ^expected}} =
             t.web
             |> post("/api/v1/requirements", %{title: "Parent", description: t.stable_body})
             |> json_response(422)

    assert %{
             "data" => %{
               "id" => parent,
               "body_revision_id" => parent_base,
               "description" => ^expected
             }
           } =
             t.web
             |> post("/api/v1/requirements", %{title: "Parent", description: expected})
             |> json_response(201)

    args = %{"parent_id" => parent, "title" => "Child", "description" => t.current_body}
    assert refusal!(call(All, "requirement-create", args)) =~ "content_preview_required"

    assert {:ok, %{"id" => child, "body_revision_id" => child_base}} =
             call(All, "requirement-create", %{args | "description" => expected})

    assert {:ok, %{"result" => "unchanged", "body_revision_id" => ^parent_base}} =
             call(All, "requirement-update", %{
               "id" => parent,
               "description" => expected,
               "base_body_revision_id" => parent_base
             })

    assert %{"data" => %{"description" => ^expected}} =
             t.web
             |> patch("/api/v1/requirements/#{child}", %{
               description: expected,
               base_body_revision_id: child_base
             })
             |> json_response(200)

    for id <- [parent, child] do
      assert %{"data" => %{"description" => ^expected}} =
               t.web |> get("/api/v1/requirements/#{id}") |> json_response(200)
    end
  end

  test "annotation and reply writes normalize prose but not the captured selection", t do
    stub(DocumentsMock, :get_document!, &Documents.get_document!/1)
    stub(AnnotationsMock, :create_annotation, &Annotations.create_annotation/2)
    stub(AnnotationsMock, :get_annotation!, &Annotations.get_annotation!/2)
    stub(AnnotationsMock, :update_annotation, &Annotations.update_annotation/2)
    stub(AnnotationsMock, :create_reply, &Annotations.create_reply/2)
    stub(AnnotationsMock, :get_reply!, &Annotations.get_reply!/2)
    stub(AnnotationsMock, :update_reply, &Annotations.update_reply/2)

    expected = t.expected
    raw = t.stable
    revised = "Revised\n\n" <> expected
    annotations = "/api/v1/documents/#{t.doc.id}/annotations"

    assert %{"data" => %{"id" => id, "content" => ^expected, "selected_text" => ^raw}} =
             t.web
             |> post(annotations, %{content: t.stable_body, selected_text: raw})
             |> json_response(201)

    assert {:ok, report} =
             call(All, "document-create_annotation", %{
               "document_id" => t.doc.id,
               "body" => t.current_body
             })

    [other | _] = String.split(report)

    assert %{"data" => %{"content" => ^expected}} =
             t.web |> get(annotations <> "/#{other}") |> json_response(200)

    assert {:ok, report} =
             call(All, "document-reply_annotation", %{
               "document_id" => t.doc.id,
               "annotation_id" => id,
               "body" => t.current_body
             })

    ["replied", "to", ^id, mcp_reply] = String.split(report)
    annotation = annotations <> "/#{id}"
    replies = annotation <> "/replies"

    assert %{"data" => %{"id" => rest_reply, "content" => ^expected}} =
             t.web |> post(replies, %{content: t.stable_body}) |> json_response(201)

    assert %{"data" => %{"content" => ^revised}} =
             t.web
             |> patch(annotation, %{content: "Revised\n\n" <> t.current_body})
             |> json_response(200)

    assert %{"data" => %{"content" => ^revised}} =
             t.web
             |> patch(replies <> "/#{rest_reply}", %{content: "Revised\n\n" <> t.current_body})
             |> json_response(200)

    assert %{
             "data" => %{
               "content" => ^revised,
               "selected_text" => ^raw,
               "replies" => [
                 %{"id" => ^mcp_reply, "content" => ^expected},
                 %{"id" => ^rest_reply, "content" => ^revised}
               ]
             }
           } = t.web |> get(annotation) |> json_response(200)
  end

  defp body(url, stable), do: "[**作者标签**](#{url} '标题')\n\nPasted: #{url}\n\n" <> untouched(stable)

  defp untouched(stable) do
    "`[code](#{stable})`\n\n[offsite](https://outside.example.test/test)\n"
  end
end
