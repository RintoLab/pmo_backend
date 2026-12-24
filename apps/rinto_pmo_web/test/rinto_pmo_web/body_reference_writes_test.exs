defmodule RintoPMOWeb.BodyReferenceWritesTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import Ecto.Query
  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.{
    Actors,
    Annotations,
    AnnotationsMock,
    Documents,
    DocumentsMock,
    Repo,
    Requirements
  }

  alias RintoPMO.Annotations.{Annotation, AnnotationReply}
  alias RintoPMO.Documents.{DocumentRevision, RevisionEvent}
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Facts, HabitManagement, Skills}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Reviews.{DraftBook, ReviewDocument}
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  @origin "https://pmo.example.test:8443"

  setup %{human_actor: human} do
    {:ok, doc} =
      Documents.create_document(%{
        actor_id: human.id,
        title: "D",
        markdown: "The exact block B"
      })

    [_title, block] = doc.latest_revision.blocks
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
    first_full = first <> "\n\n" <> first
    second = "Revised\n\n" <> first
    second_full = second <> "\n\n" <> second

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

    assert {:ok, %{current: nil, pending: [%{statement: ^first_full}]}} =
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
              current: %{id: ^revision, statement: ^first_full},
              pending: [%{id: ^next, statement: ^second_full}]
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

    create = %{"draft_book_id" => book, "title" => "MCP", "markdown" => t.current_body}

    assert %{"data" => %{"id" => rest, "version" => 1, "markdown" => ^expected}} =
             t.web
             |> post(path <> "/documents", %{title: "REST", markdown: t.stable_body})
             |> json_response(201)

    assert {:ok, %{"id" => mcp, "version" => 1}} =
             call(All, "draft_book-document_create", create)

    revisions_before = Repo.aggregate(DocumentRevision, :count)
    events_before = Repo.aggregate(RevisionEvent, :count)

    assert {:ok, %{"id" => ^rest, "version" => 1, "result" => "unchanged"}} =
             call(All, "draft_book-document_update", %{
               "draft_book_id" => book,
               "document_id" => rest,
               "base_version" => 1,
               "markdown" => t.current_body
             })

    assert %{"data" => %{"id" => ^mcp, "version" => 1, "result" => "unchanged"}} =
             t.web
             |> patch(path <> "/documents/#{mcp}", %{
               base_version: 1,
               markdown: t.stable_body
             })
             |> json_response(200)

    assert Repo.aggregate(DocumentRevision, :count) == revisions_before
    assert Repo.aggregate(RevisionEvent, :count) == events_before

    update = %{
      "draft_book_id" => book,
      "document_id" => rest,
      "base_version" => 1,
      "markdown" => "Updated\n\n" <> t.current_body
    }

    assert {:ok, %{"version" => 2}} = call(All, "draft_book-document_update", update)

    assert %{"data" => %{"version" => 2, "markdown" => ^edited}} =
             t.web
             |> patch(path <> "/documents/#{mcp}", %{
               base_version: 1,
               markdown: "Updated\n\n" <> t.stable_body
             })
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

    assert %{
             "data" => %{
               "id" => parent,
               "body_revision_id" => parent_base,
               "description" => ^expected
             }
           } =
             t.web
             |> post("/api/v1/requirements", %{title: "Parent", description: t.stable_body})
             |> json_response(201)

    args = %{"parent_id" => parent, "title" => "Child", "description" => t.current_body}

    assert {:ok, %{"id" => child, "body_revision_id" => child_base}} =
             call(All, "requirement-create", args)

    revisions_before = Repo.aggregate(DocumentRevision, :count)

    updated_events_before =
      Repo.aggregate(from(r in Receipt, where: r.type == "requirement.updated"), :count)

    assert {:ok, %{"result" => "unchanged", "body_revision_id" => ^parent_base}} =
             call(All, "requirement-update", %{
               "id" => parent,
               "description" => t.current_body,
               "base_body_revision_id" => parent_base
             })

    assert %{
             "data" => %{
               "body_revision_id" => ^child_base,
               "description" => ^expected
             }
           } =
             t.web
             |> patch("/api/v1/requirements/#{child}", %{
               description: t.stable_body,
               base_body_revision_id: child_base
             })
             |> json_response(200)

    assert Repo.aggregate(DocumentRevision, :count) == revisions_before

    assert Repo.aggregate(from(r in Receipt, where: r.type == "requirement.updated"), :count) ==
             updated_events_before

    assert {:ok,
            %{
              "result" => "updated",
              "priority" => 2,
              "body_revision_id" => ^parent_base
            }} =
             call(All, "requirement-update", %{
               "id" => parent,
               "description" => t.current_body,
               "priority" => 2,
               "base_body_revision_id" => parent_base
             })

    assert Repo.aggregate(DocumentRevision, :count) == revisions_before

    assert [%{payload: %{"changed_fields" => ["priority"]}}] =
             Repo.all(
               from(r in Receipt,
                 where: r.type == "requirement.updated",
                 order_by: [desc: r.id],
                 limit: 1
               )
             )

    for id <- [parent, child] do
      assert %{"data" => %{"description" => ^expected}} =
               t.web |> get("/api/v1/requirements/#{id}") |> json_response(200)
    end
  end

  test "dedicated bodies and discussions normalize in one round, guard deleted links, and reject invalid UTF-8/NUL",
       t do
    expected = t.expected
    edited = "Updated\n\n" <> expected
    missing = "#{@origin}/r/block/#{UUIDv7.generate()}"
    broken_body = "Missing [target](#{missing})"
    web_caller = {:web, t.human_actor.id, Actors.actor_token_generation()}
    stub(DocumentsMock, :list_documents, &Documents.list_documents/1)

    # 1. DraftBook body: single-round Guard rollback + UTF-8/NUL guard + discussion normalize/rollback
    assert %{"data" => %{"id" => book}} =
             t.web |> post("/api/v1/worksets", %{title: "Guard book"}) |> json_response(201)

    book_docs = "/api/v1/worksets/#{book}/documents"
    docs_before = Repo.aggregate(ReviewDocument, :count)
    revs_before = Repo.aggregate(DocumentRevision, :count)

    assert %{"error" => "unresolvable_references"} =
             t.web
             |> post(book_docs, %{title: "Broken", markdown: broken_body})
             |> json_response(422)

    assert refusal!(
             call(All, "draft_book-document_create", %{
               "draft_book_id" => book,
               "title" => "Broken MCP",
               "markdown" => broken_body
             })
           ) =~ "unresolvable_references"

    assert Repo.aggregate(ReviewDocument, :count) == docs_before
    assert Repo.aggregate(DocumentRevision, :count) == revs_before

    assert {:error, :validation_error, %{markdown: ["must be UTF-8 text without NUL"]}} =
             DraftBook.create(web_caller, book, %{title: "Bad", markdown: "bad\0text"})

    assert {:error, :validation_error, %{markdown: ["must be UTF-8 text without NUL"]}} =
             DraftBook.create(web_caller, book, %{title: "Bad", markdown: <<0xFF>>})

    assert %{
             "data" => %{
               "id" => book_doc,
               "revision_id" => _book_rev,
               "blocks" => [_, %{"block_id" => book_block} | _]
             }
           } =
             t.web
             |> post(book_docs, %{title: "Discuss", markdown: "Anchor body"})
             |> json_response(201)

    assert %{
             "data" => %{
               "content_document_id" => book_content_doc,
               "document_revision_id" => book_phys_rev
             }
           } = t.web |> get("#{book_docs}/#{book_doc}") |> json_response(200)

    book_notes = "/api/v1/documents/#{book_content_doc}/revisions/#{book_phys_rev}/annotations"
    notes_before = Repo.aggregate(Annotation, :count)

    assert %{"error" => "unresolvable_references"} =
             t.web
             |> post(book_notes, %{block_id: book_block, content: broken_body})
             |> json_response(422)

    assert Repo.aggregate(Annotation, :count) == notes_before

    assert %{"error" => "validation_error"} =
             t.web
             |> post(book_notes, %{block_id: book_block, content: "bad\0note"})
             |> json_response(422)

    assert %{"data" => %{"id" => book_root, "content" => ^expected}} =
             t.web
             |> post(book_notes, %{block_id: book_block, content: t.stable_body})
             |> json_response(201)

    replies_before = Repo.aggregate(AnnotationReply, :count)

    assert %{"error" => "unresolvable_references"} =
             t.web
             |> post("#{book_notes}/#{book_root}/replies", %{content: broken_body})
             |> json_response(422)

    assert Repo.aggregate(AnnotationReply, :count) == replies_before

    assert %{"data" => %{"content" => ^expected}} =
             t.web
             |> post("#{book_notes}/#{book_root}/replies", %{content: t.current_body})
             |> json_response(201)

    # 2. Requirement body: single-round Guard rollback, UTF-8/NUL guard, title-only isolation, discussion
    reqs_before = Repo.aggregate(Requirement, :count)
    revs_before = Repo.aggregate(DocumentRevision, :count)

    assert %{"error" => "unresolvable_references"} =
             t.web
             |> post("/api/v1/requirements", %{title: "Broken req", description: broken_body})
             |> json_response(422)

    assert refusal!(
             call(All, "requirement-create", %{
               "title" => "Broken MCP req",
               "description" => broken_body
             })
           ) =~ "unresolvable_references"

    assert Repo.aggregate(Requirement, :count) == reqs_before
    assert Repo.aggregate(DocumentRevision, :count) == revs_before

    assert {:error, :validation_error, %{description: ["must be UTF-8 text without NUL"]}} =
             Requirements.create_requirement(web_caller, %{
               "title" => "Bad",
               "description" => "bad\0desc"
             })

    assert {:error, :validation_error, %{description: ["must be UTF-8 text without NUL"]}} =
             Requirements.create_requirement(web_caller, %{
               "title" => "Bad",
               "description" => <<0xFF>>
             })

    assert %{
             "data" => %{
               "id" => req_id,
               "body_revision_id" => req_rev,
               "blocks" => [_, %{"block_id" => req_block} | _]
             }
           } =
             t.web
             |> post("/api/v1/requirements", %{title: "Req title", description: t.stable_body})
             |> json_response(201)

    {:ok, _cred, update_only_token} =
      issue(t.human_actor, t.current_actor.id, ["tool:requirement_update"])

    assert {:ok, %{"id" => ^req_id, "result" => "updated", "body_revision_id" => req_rev2}} =
             call(
               All,
               "requirement-update",
               %{
                 "id" => req_id,
                 "title" => "Renamed without read grant",
                 "base_body_revision_id" => req_rev
               },
               %{"authorization" => "Bearer " <> update_only_token}
             )

    assert req_rev2 != req_rev

    assert %{
             "data" => %{
               "title" => "Renamed without read grant",
               "description" => ^expected,
               "content_document_id" => req_content_doc,
               "document_revision_id" => ^req_rev2
             }
           } = t.web |> get("/api/v1/requirements/#{req_id}") |> json_response(200)

    req_notes = "/api/v1/documents/#{req_content_doc}/revisions/#{req_rev2}/annotations"
    notes_before = Repo.aggregate(Annotation, :count)

    assert %{"error" => "unresolvable_references"} =
             t.web
             |> post(req_notes, %{block_id: req_block, content: broken_body})
             |> json_response(422)

    assert Repo.aggregate(Annotation, :count) == notes_before

    assert %{"error" => "validation_error"} =
             t.web
             |> post(req_notes, %{block_id: req_block, content: "bad\0req"})
             |> json_response(422)

    assert %{"data" => %{"id" => req_root, "content" => ^expected}} =
             t.web
             |> post(req_notes, %{block_id: req_block, content: t.stable_body})
             |> json_response(201)

    replies_before = Repo.aggregate(AnnotationReply, :count)

    assert %{"error" => "unresolvable_references"} =
             t.web
             |> post("#{req_notes}/#{req_root}/replies", %{content: broken_body})
             |> json_response(422)

    assert Repo.aggregate(AnnotationReply, :count) == replies_before

    assert %{"data" => %{"content" => ^expected}} =
             t.web
             |> post("#{req_notes}/#{req_root}/replies", %{content: t.current_body})
             |> json_response(201)

    # 3. Knowledge manuscripts (register/propose/replay/preview) & discussion
    register_args = %{
      "title" => "Normalized fact",
      "markdown" => t.stable_body,
      "request_id" => "fact-norm-1"
    }

    assert {:ok, %{"id" => fact_id, "revision_id" => fact_r1, "result" => "submitted"}} =
             call(All, "fact-register", register_args)

    assert {:ok, %{"id" => ^fact_id, "revision_id" => ^fact_r1, "result" => "replayed"}} =
             call(All, "fact-register", register_args)

    assert {:ok, %{"id" => ^fact_id, "revision_id" => ^fact_r1, "result" => "replayed"}} =
             call(All, "fact-register", %{register_args | "markdown" => expected})

    assert %{"status" => "confirmed"} =
             t.web
             |> post("/api/v1/facts/#{fact_id}/confirm", %{
               revision_id: fact_r1,
               expected_current_revision_id: nil
             })
             |> json_response(200)

    assert %{
             "data" => %{
               "canonical" => %{"markdown" => ^edited},
               "from_current" => %{"revision_id" => ^fact_r1}
             }
           } =
             t.web
             |> post("/api/v1/facts/#{fact_id}/revisions/preview", %{
               base_revision_id: fact_r1,
               expected_pending_revision_id: nil,
               title: "Normalized fact",
               markdown: "Updated\n\n" <> t.current_body,
               request_id: "fact-preview-1"
             })
             |> json_response(200)

    assert {:ok, %{"revision_id" => ^fact_r1, "result" => "unchanged"}} =
             call(All, "fact-propose_correction", %{
               "id" => fact_id,
               "base_revision_id" => fact_r1,
               "expected_pending_revision_id" => nil,
               "title" => "Normalized fact",
               "markdown" => t.current_body,
               "request_id" => "fact-same-1"
             })

    assert {:ok, %{"revision_id" => fact_r2, "result" => "submitted"}} =
             call(All, "fact-propose_correction", %{
               "id" => fact_id,
               "base_revision_id" => fact_r1,
               "expected_pending_revision_id" => nil,
               "title" => "Normalized fact",
               "markdown" => "Updated\n\n" <> t.current_body,
               "request_id" => "fact-upd-1"
             })

    assert %{
             "data" => %{
               "content_document_id" => fact_content_doc,
               "document_revision_id" => fact_phys_rev,
               "blocks" => [_, %{"block_id" => fact_block, "content" => ^edited}]
             }
           } =
             t.web |> get("/api/v1/facts/#{fact_id}/revisions/#{fact_r2}") |> json_response(200)

    fact_notes = "/api/v1/documents/#{fact_content_doc}/revisions/#{fact_phys_rev}/annotations"
    notes_before = Repo.aggregate(Annotation, :count)

    assert %{"error" => "unresolvable_references"} =
             t.web
             |> post(fact_notes, %{block_id: fact_block, content: broken_body})
             |> json_response(422)

    assert Repo.aggregate(Annotation, :count) == notes_before

    assert %{"error" => "validation_error"} =
             t.web
             |> post(fact_notes, %{block_id: fact_block, content: "bad\0fact"})
             |> json_response(422)

    assert %{"data" => %{"id" => fact_root, "content" => ^expected}} =
             t.web
             |> post(fact_notes, %{block_id: fact_block, content: t.stable_body})
             |> json_response(201)

    replies_before = Repo.aggregate(AnnotationReply, :count)

    assert %{"error" => "unresolvable_references"} =
             t.web
             |> post("#{fact_notes}/#{fact_root}/replies", %{content: broken_body})
             |> json_response(422)

    assert Repo.aggregate(AnnotationReply, :count) == replies_before

    assert %{"data" => %{"content" => ^expected}} =
             t.web
             |> post("#{fact_notes}/#{fact_root}/replies", %{content: t.current_body})
             |> json_response(201)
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
    revised = "Revised\n\n" <> expected
    rev_id = t.doc.latest_revision.id
    [_title, body_block] = t.doc.latest_revision.blocks
    annotations = "/api/v1/documents/#{t.doc.id}/annotations"

    assert %{
             "data" => %{
               "id" => id,
               "content" => ^expected,
               "selected_text" => "The exact block"
             }
           } =
             t.web
             |> post(annotations, %{
               revision_id: rev_id,
               block_id: body_block.block_id,
               content: t.stable_body,
               selection: %{start: 0, end: 15, quote: "The exact block"}
             })
             |> json_response(201)

    assert {:ok, report} =
             call(All, "document-create_annotation", %{
               "document_id" => t.doc.id,
               "revision_id" => rev_id,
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
               "selected_text" => "The exact block",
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
