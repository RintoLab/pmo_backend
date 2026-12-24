defmodule RintoPMOWeb.V1.RevisionDiscussionControllerTest do
  use RintoPMOWeb.ConnCase, async: true

  alias RintoPMO.Annotations.Annotation
  alias RintoPMO.Attachments.{Key, Storage}
  alias RintoPMO.{Cases, Repo, Requirements, Reviews}
  alias RintoPMO.Cases.{Access, Case}

  alias RintoPMO.Documents.{
    ChangeSnapshot,
    Document,
    DocumentBlock,
    DocumentRevision,
    NativeDocuments
  }

  alias RintoPMO.Knowledge.{Fact, FactRevision}
  alias RintoPMO.Reviews.DocumentRevision, as: ReviewDocumentRevision
  alias RintoPMO.Reviews.{DraftBook, ReviewDocument}

  defp web_caller(actor), do: {:web, actor.id, RintoPMO.Actors.actor_token_generation()}

  defp create_targets(actor) do
    # 1. Native document
    {:ok, native_doc} =
      NativeDocuments.create(actor, %{
        "scope" => "native",
        "title" => "Native Title",
        "markdown" => "Native body paragraph"
      })

    native_rev = native_doc.latest_revision

    # 2. DraftBook document
    {:ok, book} = Reviews.create_review(%{"title" => "Draft Book"})

    {:ok, draft_item} =
      DraftBook.create(web_caller(actor), book.id, %{
        "title" => "Draft Title",
        "markdown" => "Draft body paragraph"
      })

    item = Repo.get!(ReviewDocument, draft_item.id)
    draft_rev = Repo.get_by!(ReviewDocumentRevision, document_id: item.id, version: 1)

    # 3. Fact & Habit
    fact_pair = create_knowledge_target(actor, :fact)
    habit_pair = create_knowledge_target(actor, :habit)

    # 4. Requirement body
    {:ok, {req, _}} =
      Requirements.create_requirement(web_caller(actor), %{
        "title" => "Req Title",
        "description" => "Req body paragraph"
      })

    # 5. Case
    {:ok, created_case} =
      Cases.Content.register(Access.web(actor), %{
        "request_id" => UUIDv7.generate(),
        "title" => "Case Title",
        "markdown" => "Case body paragraph"
      })

    case_record = Repo.get!(Case, created_case["id"])

    %{
      native: {native_doc.id, native_rev.id},
      draft_book: {item.document_id, draft_rev.document_revision_id},
      fact: fact_pair,
      habit: habit_pair,
      requirement_body: {req.document_id, req.body_revision_id},
      case: {case_record.document_id, created_case["revision_id"]},
      book: book,
      req: req,
      case_record: case_record
    }
  end

  defp create_knowledge_target(actor, type) do
    doc =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    rev =
      Repo.insert!(%DocumentRevision{document_id: doc.id, creator_id: actor.id, is_latest: true})

    Repo.insert!(%DocumentBlock{
      revision_id: rev.id,
      actor_id: actor.id,
      block_id: UUIDv7.generate(),
      role: :title,
      position: 0,
      content: "#{type} Title"
    })

    Repo.insert!(%DocumentBlock{
      revision_id: rev.id,
      actor_id: actor.id,
      block_id: UUIDv7.generate(),
      role: :body,
      position: 1,
      content: "#{type} body paragraph"
    })

    fact =
      Repo.insert!(%Fact{
        type: type,
        content_source: :dedicated,
        document_id: doc.id,
        actor_id: actor.id,
        registered_at: DateTime.utc_now(),
        registered_via: %{"channel" => "web"}
      })

    Repo.insert!(%FactRevision{
      fact_id: fact.id,
      status: :confirmed,
      content_document_id: doc.id,
      document_revision_id: rev.id,
      proposed_at: DateTime.utc_now(),
      proposed_via: %{"channel" => "web"},
      reviewed_at: DateTime.utc_now(),
      reviewed_by: actor.id
    })

    {doc.id, rev.id}
  end

  test "unified revision read and full annotation/reply/confirm lifecycle works identically across all 5 resource types with cache-control: no-store",
       %{conn: conn, current_actor: actor} do
    targets = create_targets(actor)

    for kind <- [:native, :draft_book, :fact, :habit, :requirement_body, :case] do
      {doc_id, rev_id} = Map.fetch!(targets, kind)
      base = "/api/v1/documents/#{doc_id}/revisions/#{rev_id}"

      # GET exact revision with cache-control: no-store
      rev_conn = get(conn, base)
      assert "no-store" in get_resp_header(rev_conn, "cache-control")
      %{"data" => rev_data} = json_response(rev_conn, 200)
      assert rev_data["id"] == rev_id
      assert rev_data["document_id"] == doc_id

      assert [%{"role" => "title"}, %{"role" => "body", "block_id" => body_block_id}] =
               rev_data["blocks"]

      # Create annotation on block with selection
      %{"data" => ann} =
        conn
        |> post(base <> "/annotations", %{
          "content" => "first note on #{kind}",
          "block_id" => body_block_id,
          "selection" => %{
            "start" => 0,
            "end" => 4,
            "quote" => binary_part(Enum.at(rev_data["blocks"], 1)["content"], 0, 4)
          }
        })
        |> json_response(201)

      assert ann["replies"] == []
      ann_id = ann["id"]

      # Edit annotation (PATCH)
      %{"data" => edited} =
        conn
        |> patch(base <> "/annotations/#{ann_id}", %{"content" => "edited note"})
        |> json_response(200)

      assert edited["content"] == "edited note"

      # Confirm annotation
      %{"data" => confirmed} =
        conn
        |> post(base <> "/annotations/#{ann_id}/confirm", %{"confirmed_by_revision_id" => rev_id})
        |> json_response(200)

      assert is_binary(confirmed["confirmed_at"])
      assert confirmed["confirmed_by_revision_id"] == rev_id

      # Confirmed thread STILL accepts replies!
      %{"data" => reply} =
        conn
        |> post(base <> "/annotations/#{ann_id}/replies", %{"content" => "reply after confirm"})
        |> json_response(201)

      reply_id = reply["id"]

      # Edit reply
      %{"data" => edited_reply} =
        conn
        |> patch(base <> "/annotations/#{ann_id}/replies/#{reply_id}", %{
          "content" => "reply edited"
        })
        |> json_response(200)

      assert edited_reply["content"] == "reply edited"

      # Unconfirm annotation
      %{"data" => unconfirmed} =
        conn
        |> delete(base <> "/annotations/#{ann_id}/confirm")
        |> json_response(200)

      assert is_nil(unconfirmed["confirmed_at"])
      assert is_nil(unconfirmed["confirmed_by_revision_id"])

      # List annotations preloads replies in order
      %{"data" => [listed]} = conn |> get(base <> "/annotations") |> json_response(200)
      assert listed["id"] == ann_id
      assert [%{"id" => ^reply_id, "content" => "reply edited"}] = listed["replies"]

      # Delete reply -> 204
      assert response(delete(conn, base <> "/annotations/#{ann_id}/replies/#{reply_id}"), 204) ==
               ""

      # Delete annotation -> 204
      assert response(delete(conn, base <> "/annotations/#{ann_id}"), 204) == ""

      assert %{"data" => []} = conn |> get(base <> "/annotations") |> json_response(200)
    end
  end

  test "proposal diff annotations (change_snapshot_id != nil) are hidden from all single-annotation revision endpoints",
       %{conn: conn, current_actor: actor} do
    {:ok, doc} =
      NativeDocuments.create(actor, %{
        "scope" => "native",
        "title" => "Doc",
        "markdown" => "Body"
      })

    rev = doc.latest_revision

    snap =
      Repo.insert!(%ChangeSnapshot{
        document_id: doc.id,
        base_revision_id: rev.id,
        actor_id: actor.id,
        computed_at: DateTime.utc_now(),
        change: %{"operation" => "title", "after" => "New"}
      })

    diff_ann =
      Repo.insert!(%Annotation{
        document_id: doc.id,
        revision_id: rev.id,
        change_snapshot_id: snap.id,
        actor_id: actor.id,
        content: "proposal note"
      })

    base = "/api/v1/documents/#{doc.id}/revisions/#{rev.id}"

    assert %{"data" => []} = conn |> get(base <> "/annotations") |> json_response(200)

    assert %{"error" => "not_found"} =
             conn |> get(base <> "/annotations/#{diff_ann.id}") |> json_response(404)

    assert %{"error" => "not_found"} =
             conn
             |> patch(base <> "/annotations/#{diff_ann.id}", %{"content" => "x"})
             |> json_response(404)

    assert %{"error" => "not_found"} =
             conn |> delete(base <> "/annotations/#{diff_ann.id}") |> json_response(404)

    assert %{"error" => "not_found"} =
             conn
             |> post(base <> "/annotations/#{diff_ann.id}/replies", %{"content" => "x"})
             |> json_response(404)

    assert %{"error" => "not_found"} =
             conn
             |> post(base <> "/annotations/#{diff_ann.id}/confirm", %{})
             |> json_response(404)
  end

  test "prepare_upload rejects reply_id without annotation_id with 422 and rejects archived parents with 409 document_read_only",
       %{conn: conn, current_actor: actor} do
    targets = create_targets(actor)
    {doc_id, rev_id} = targets.draft_book
    base = "/api/v1/documents/#{doc_id}/revisions/#{rev_id}"

    assert %{"error" => "validation_error"} =
             conn
             |> post(base <> "/attachments/uploads", %{
               "content_type" => "image/png",
               "reply_id" => UUIDv7.generate()
             })
             |> json_response(422)

    # Archive parent book -> read is 200, writes are 409 document_read_only
    Repo.update!(Ecto.Changeset.change(targets.book, archived_at: DateTime.utc_now()))

    assert %{"data" => %{"id" => ^rev_id}} = conn |> get(base) |> json_response(200)

    assert %{"error" => "document_read_only"} =
             conn
             |> post(base <> "/annotations", %{"content" => "blocked"})
             |> json_response(409)
  end

  test "native dual-track attachment download parses res_key with extension and bare UUID across revision blocks and annotations",
       %{conn: conn, current_actor: actor} do
    att =
      insert(:attachment,
        actor: actor,
        extension: "png",
        is_dedicated: false,
        mime_type: "image/png"
      )

    key = Key.from_record(att)

    {:ok, doc} =
      NativeDocuments.create(actor, %{
        "scope" => "native",
        "title" => "With Image",
        "markdown" => "See ![pic](rinto://attachment/#{key})"
      })

    rev = doc.latest_revision
    base = "/api/v1/documents/#{doc.id}/revisions/#{rev.id}"

    Req.Test.stub(Storage, fn req_conn ->
      Plug.Conn.send_resp(req_conn, 200, "PNGDATA")
    end)

    # Full res_key (<uuid>.png)
    resp1 = get(conn, base <> "/attachments/#{key}/content")
    assert response(resp1, 200) == "PNGDATA"
    assert "no-store" in get_resp_header(resp1, "cache-control")

    # Bare UUID (<uuid>)
    resp2 = get(conn, base <> "/attachments/#{att.id}/content")
    assert response(resp2, 200) == "PNGDATA"

    # Unreferenced ordinary attachment -> 404
    other = insert(:attachment, actor: actor, extension: "png", is_dedicated: false)

    assert %{"error" => "not_found"} =
             conn
             |> get(base <> "/attachments/#{Key.from_record(other)}/content")
             |> json_response(404)
  end

  test "GET /annotations does not execute N+1 queries as annotation count grows",
       %{conn: conn, current_actor: actor} do
    {:ok, doc} =
      NativeDocuments.create(actor, %{
        "scope" => "native",
        "title" => "N+1 Test",
        "markdown" => "Body"
      })

    rev = doc.latest_revision
    base = "/api/v1/documents/#{doc.id}/revisions/#{rev.id}"

    # 1 annotation with 2 replies
    %{"data" => %{"id" => a1}} =
      conn |> post(base <> "/annotations", %{"content" => "a1"}) |> json_response(201)

    conn |> post(base <> "/annotations/#{a1}/replies", %{"content" => "r1"}) |> json_response(201)
    conn |> post(base <> "/annotations/#{a1}/replies", %{"content" => "r2"}) |> json_response(201)

    q1 =
      count_queries(fn ->
        assert %{"data" => [_]} = conn |> get(base <> "/annotations") |> json_response(200)
      end)

    # Add 7 more annotations with replies
    for i <- 2..8 do
      %{"data" => %{"id" => aid}} =
        conn |> post(base <> "/annotations", %{"content" => "a#{i}"}) |> json_response(201)

      conn
      |> post(base <> "/annotations/#{aid}/replies", %{"content" => "r#{i}"})
      |> json_response(201)
    end

    q8 =
      count_queries(fn ->
        assert %{"data" => rows} = conn |> get(base <> "/annotations") |> json_response(200)
        assert length(rows) == 8
      end)

    assert q1 == q8
  end

  defp count_queries(fun) do
    parent = self()
    ref = make_ref()
    handler_id = "n-plus-one-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:rinto_pmo, :repo, :query],
      fn _event, _meas, _meta, _cfg -> send(parent, {:query, ref}) end,
      nil
    )

    try do
      fun.()
      drain_queries(ref, 0)
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain_queries(ref, acc) do
    receive do
      {:query, ^ref} -> drain_queries(ref, acc + 1)
    after
      0 -> acc
    end
  end
end
