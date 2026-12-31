defmodule RintoPMOWeb.V1.DocumentLabelsAndDirectoryTest do
  use RintoPMOWeb.ConnCase, async: false

  import Ecto.Query

  alias RintoPMO.Cases.Case
  alias RintoPMO.Documents.NativeDocuments
  alias RintoPMO.Knowledge.{Fact, Labels, Manuscripts}
  alias RintoPMO.Properties
  alias RintoPMO.Repo
  alias RintoPMOWeb.MCPHelpers

  setup %{current_actor: owner} do
    Mox.stub_with(RintoPMO.DocumentsMock, RintoPMO.Documents)

    {:ok, %{options: [selected, shortlist, rejected]}} =
      Properties.create_property(
        %{
          "name" => "DocTag-#{System.unique_integer([:positive])}",
          "options" => [
            %{"value" => "selected"},
            %{"value" => "shortlist"},
            %{"value" => "rejected"}
          ]
        },
        %{actor_id: owner.id, channel: "test"}
      )

    %{
      owner: owner,
      selected: selected,
      shortlist: shortlist,
      rejected: rejected
    }
  end

  describe "DraftBook directory filtering, projections, integrity, and no-store" do
    test "supports workset/review selection workflow with label_ids, label_match, q, and cross-book isolation",
         %{conn: conn, selected: selected, shortlist: shortlist, rejected: rejected} do
      %{"data" => %{"id" => book1_id}} =
        conn |> post("/api/v1/worksets", %{title: "Book 1"}) |> json_response(201)

      %{"data" => %{"id" => book2_id}} =
        conn |> post("/api/v1/worksets", %{title: "Book 2"}) |> json_response(201)

      %{"data" => doc1} =
        conn
        |> post("/api/v1/worksets/#{book1_id}/documents", %{
          title: "Alpha Draft",
          markdown: "First candidate"
        })
        |> json_response(201)

      %{"data" => doc2} =
        conn
        |> post("/api/v1/worksets/#{book1_id}/documents", %{
          title: "Beta Draft",
          markdown: "Second candidate"
        })
        |> json_response(201)

      %{"data" => other_doc} =
        conn
        |> post("/api/v1/worksets/#{book2_id}/documents", %{
          title: "Other Book Draft",
          markdown: "Should stay isolated"
        })
        |> json_response(201)

      assert is_binary(doc1["content_document_id"])
      assert is_binary(doc1["document_revision_id"])

      # PATCH also includes content_document_id and document_revision_id
      %{"data" => updated_doc1} =
        conn
        |> patch("/api/v1/worksets/#{book1_id}/documents/#{doc1["id"]}", %{
          base_version: 1,
          title: "Alpha Draft Updated",
          markdown: "First candidate revised"
        })
        |> json_response(200)

      assert updated_doc1["content_document_id"] == doc1["content_document_id"]
      assert is_binary(updated_doc1["document_revision_id"])
      assert updated_doc1["document_revision_id"] != doc1["document_revision_id"]

      # Bind labels directly to dedicated content_document_id
      bind_conn =
        put(conn, "/api/v1/documents/#{doc1["content_document_id"]}/labels/#{selected.id}", %{})

      assert get_resp_header(bind_conn, "cache-control") == ["no-store"]
      assert %{"data" => %{"id" => sid}} = json_response(bind_conn, 200)
      assert sid == selected.id

      assert %{"data" => %{"id" => _}} =
               conn
               |> put(
                 "/api/v1/documents/#{doc1["content_document_id"]}/labels/#{shortlist.id}",
                 %{}
               )
               |> json_response(200)

      assert %{"data" => %{"id" => _}} =
               conn
               |> put(
                 "/api/v1/documents/#{doc2["content_document_id"]}/labels/#{selected.id}",
                 %{}
               )
               |> json_response(200)

      assert %{"data" => %{"id" => _}} =
               conn
               |> put(
                 "/api/v1/documents/#{other_doc["content_document_id"]}/labels/#{selected.id}",
                 %{}
               )
               |> json_response(200)

      # GET /documents/:id/labels returns data + writable: true + no-store
      lbl_conn = get(conn, "/api/v1/documents/#{doc1["content_document_id"]}/labels")
      assert get_resp_header(lbl_conn, "cache-control") == ["no-store"]
      assert %{"data" => labels, "writable" => true} = json_response(lbl_conn, 200)
      assert MapSet.new(labels, & &1["id"]) == MapSet.new([selected.id, shortlist.id])

      # GET /worksets/:id and /reviews/:id return content_document_id & content_labels + no-store
      show_conn = get(conn, "/api/v1/worksets/#{book1_id}")
      assert get_resp_header(show_conn, "cache-control") == ["no-store"]

      # Workset/Review PATCH and restore also return directory with content_labels + no-store
      patch_conn = patch(conn, "/api/v1/worksets/#{book1_id}", %{title: "Book 1 Renamed"})
      assert get_resp_header(patch_conn, "cache-control") == ["no-store"]
      assert %{"data" => %{"documents" => [_, _]}} = json_response(patch_conn, 200)

      assert response(delete(conn, "/api/v1/worksets/#{book1_id}"), 204) == ""
      restore_conn = post(conn, "/api/v1/worksets/#{book1_id}/restore", %{})
      assert get_resp_header(restore_conn, "cache-control") == ["no-store"]
      assert %{"data" => %{"documents" => [_, _]}} = json_response(restore_conn, 200)

      review_patch_conn = patch(conn, "/api/v1/reviews/#{book1_id}", %{title: "Book 1"})
      assert get_resp_header(review_patch_conn, "cache-control") == ["no-store"]
      assert %{"data" => %{"documents" => [_, _]}} = json_response(review_patch_conn, 200)

      assert %{"data" => %{"document_count" => 2, "documents" => [entry1, entry2]}} =
               json_response(show_conn, 200)

      assert entry1["id"] == doc1["id"]
      assert entry1["content_document_id"] == doc1["content_document_id"]

      assert MapSet.new(entry1["content_labels"], & &1["id"]) ==
               MapSet.new([selected.id, shortlist.id])

      assert entry2["id"] == doc2["id"]
      assert entry2["content_document_id"] == doc2["content_document_id"]
      assert Enum.map(entry2["content_labels"], & &1["id"]) == [selected.id]

      # Directory filtering: any, all, q intersection, and cross-book isolation
      any_conn =
        get(conn, "/api/v1/worksets/#{book1_id}/documents", %{
          label_ids: "#{selected.id},#{rejected.id}",
          label_match: "any"
        })

      assert get_resp_header(any_conn, "cache-control") == ["no-store"]
      assert %{"data" => any_rows} = json_response(any_conn, 200)
      assert Enum.map(any_rows, & &1["id"]) == [doc1["id"], doc2["id"]]

      assert %{"data" => [all_row]} =
               conn
               |> get("/api/v1/worksets/#{book1_id}/documents", %{
                 label_ids: "#{selected.id},#{shortlist.id}",
                 label_match: "all"
               })
               |> json_response(200)

      assert all_row["id"] == doc1["id"]

      assert %{"data" => [q_row]} =
               conn
               |> get("/api/v1/reviews/#{book1_id}/documents", %{
                 q: "Beta",
                 label_ids: selected.id
               })
               |> json_response(200)

      assert q_row["id"] == doc2["id"]
      assert q_row["review_id"] == book1_id

      # Validation failures on label filter params
      for bad_qs <- [
            "label_ids=",
            "label_ids=not-a-uuid",
            "label_match=all",
            "label_ids=#{selected.id}&label_match=xor",
            "label_ids=#{selected.id}&label_ids=#{shortlist.id}",
            "label_ids=#{selected.id}&label_match=any&label_match=all",
            "label_ids=" <> Enum.map_join(1..51, ",", fn _ -> UUIDv7.generate() end)
          ] do
        bad_conn = get(conn, "/api/v1/worksets/#{book1_id}/documents?#{bad_qs}")
        assert get_resp_header(bad_conn, "cache-control") == ["no-store"]
        assert %{"error" => "bad_request"} = json_response(bad_conn, 400)
      end

      # Missing book -> 404 with no-store
      missing_conn = get(conn, "/api/v1/worksets/#{UUIDv7.generate()}/documents")
      assert get_resp_header(missing_conn, "cache-control") == ["no-store"]
      assert %{"error" => "not_found"} = json_response(missing_conn, 404)

      # Unbind returns 204 with no-store
      unbind_conn =
        delete(conn, "/api/v1/documents/#{doc1["content_document_id"]}/labels/#{shortlist.id}")

      assert get_resp_header(unbind_conn, "cache-control") == ["no-store"]
      assert response(unbind_conn, 204) == ""
    end

    test "returns 500 content_integrity_error when any book item has multi-owner collision even under filter",
         %{conn: conn, selected: selected} do
      %{"data" => %{"id" => book_id}} =
        conn |> post("/api/v1/worksets", %{title: "Corrupt Book"}) |> json_response(201)

      %{"data" => doc1} =
        conn
        |> post("/api/v1/worksets/#{book_id}/documents", %{title: "Good", markdown: "Ok"})
        |> json_response(201)

      %{"data" => doc2} =
        conn
        |> post("/api/v1/worksets/#{book_id}/documents", %{title: "Collided", markdown: "Bad"})
        |> json_response(201)

      conn
      |> put("/api/v1/documents/#{doc1["content_document_id"]}/labels/#{selected.id}", %{})
      |> json_response(200)

      # Inject a Case sharing doc2's physical document_id
      Repo.insert!(%Case{document_id: doc2["content_document_id"]})

      err_conn =
        get(conn, "/api/v1/worksets/#{book_id}/documents", %{q: "Good", label_ids: selected.id})

      assert get_resp_header(err_conn, "cache-control") == ["no-store"]
      assert %{"error" => "content_integrity_error"} = json_response(err_conn, 500)
    end
  end

  describe "GET /api/v1/documents label filtering" do
    test "filters native documents by label_ids and label_match without altering requirement_candidates",
         %{conn: conn, owner: owner, selected: selected, shortlist: shortlist} do
      req = insert(:requirement, title: "Req Scope")

      {:ok, d1} =
        NativeDocuments.create(owner, %{
          "scope" => "native",
          "title" => "Native 1",
          "markdown" => "Body 1"
        })

      {:ok, d2} =
        NativeDocuments.create(owner, %{
          "scope" => "native",
          "title" => "Native 2",
          "markdown" => "Body 2"
        })

      conn |> put("/api/v1/documents/#{d1.id}/labels/#{selected.id}", %{}) |> json_response(200)
      conn |> put("/api/v1/documents/#{d1.id}/labels/#{shortlist.id}", %{}) |> json_response(200)
      conn |> put("/api/v1/documents/#{d2.id}/labels/#{selected.id}", %{}) |> json_response(200)

      list_conn = get(conn, "/api/v1/documents", %{label_ids: selected.id})
      assert get_resp_header(list_conn, "cache-control") == ["no-store"]
      assert %{"data" => any_docs} = json_response(list_conn, 200)

      assert MapSet.new(any_docs, & &1["id"]) == MapSet.new([d1.id, d2.id])

      assert %{"data" => [all_doc]} =
               conn
               |> get("/api/v1/documents", %{
                 label_ids: "#{selected.id},#{shortlist.id}",
                 label_match: "all"
               })
               |> json_response(200)

      assert all_doc["id"] == d1.id

      assert %{"error" => "bad_request"} =
               conn
               |> get("/api/v1/documents?label_match=all")
               |> json_response(400)

      assert %{"error" => "bad_request"} =
               conn
               |> get("/api/v1/documents?label_ids=#{selected.id}&label_ids=#{shortlist.id}")
               |> json_response(400)

      # requirement_candidates unaffected
      assert %{"data" => candidates} =
               conn
               |> get("/api/v1/documents", %{
                 scope: "requirement_candidates",
                 requirement_id: req.id
               })
               |> json_response(200)

      assert MapSet.new(candidates, & &1["id"]) == MapSet.new([d1.id, d2.id])
    end
  end

  describe "real-route content_document_id projections and cross-version replays" do
    test "requirements create/show/update and /body/revisions expose content_document_id with no-store",
         %{conn: conn} do
      # Static route /requirements/label-candidates must not be shadowed by /:id
      assert %{"data" => _} =
               conn |> get("/api/v1/requirements/label-candidates") |> json_response(200)

      create_conn =
        post(conn, "/api/v1/requirements", %{title: "Req One", description: "Body one"})

      assert get_resp_header(create_conn, "cache-control") == ["no-store"]
      assert %{"data" => created} = json_response(create_conn, 201)

      assert is_binary(created["content_document_id"])
      assert is_binary(created["document_revision_id"])

      show_conn = get(conn, "/api/v1/requirements/#{created["id"]}")
      assert get_resp_header(show_conn, "cache-control") == ["no-store"]
      assert %{"data" => shown} = json_response(show_conn, 200)
      assert shown["content_document_id"] == created["content_document_id"]

      update_conn =
        patch(conn, "/api/v1/requirements/#{created["id"]}", %{
          description: "Body two",
          base_body_revision_id: created["body_revision_id"]
        })

      assert get_resp_header(update_conn, "cache-control") == ["no-store"]
      assert %{"data" => updated} = json_response(update_conn, 200)

      assert updated["content_document_id"] == created["content_document_id"]
      assert updated["document_revision_id"] == updated["body_revision_id"]

      revs_conn = get(conn, "/api/v1/requirements/#{created["id"]}/body/revisions")
      assert get_resp_header(revs_conn, "cache-control") == ["no-store"]
      assert %{"data" => revisions} = json_response(revs_conn, 200)

      assert Enum.all?(revisions, &(&1["content_document_id"] == created["content_document_id"]))

      exact_conn =
        get(
          conn,
          "/api/v1/requirements/#{created["id"]}/body/revisions/#{updated["body_revision_id"]}"
        )

      assert get_resp_header(exact_conn, "cache-control") == ["no-store"]
      assert %{"data" => exact} = json_response(exact_conn, 200)

      assert exact["content_document_id"] == created["content_document_id"]
    end

    test "worksets and reviews document create/show/update and revisions expose content_document_id with no-store",
         %{conn: conn} do
      for prefix <- ["/api/v1/worksets", "/api/v1/reviews"] do
        book_conn = post(conn, prefix, %{title: "NoStore Book #{prefix}"})
        assert get_resp_header(book_conn, "cache-control") == ["no-store"]
        %{"data" => %{"id" => book_id}} = json_response(book_conn, 201)

        create_conn =
          post(conn, "#{prefix}/#{book_id}/documents", %{
            title: "Draft Item",
            markdown: "Initial body"
          })

        assert get_resp_header(create_conn, "cache-control") == ["no-store"]
        assert %{"data" => created} = json_response(create_conn, 201)
        assert is_binary(created["content_document_id"])
        assert is_binary(created["document_revision_id"])

        show_conn = get(conn, "#{prefix}/#{book_id}/documents/#{created["id"]}")
        assert get_resp_header(show_conn, "cache-control") == ["no-store"]
        assert %{"data" => shown} = json_response(show_conn, 200)
        assert shown["content_document_id"] == created["content_document_id"]

        patch_conn =
          patch(conn, "#{prefix}/#{book_id}/documents/#{created["id"]}", %{
            base_version: created["version"],
            markdown: "Updated body"
          })

        assert get_resp_header(patch_conn, "cache-control") == ["no-store"]
        assert %{"data" => updated} = json_response(patch_conn, 200)
        assert updated["content_document_id"] == created["content_document_id"]

        revs_conn = get(conn, "#{prefix}/#{book_id}/documents/#{created["id"]}/revisions")
        assert get_resp_header(revs_conn, "cache-control") == ["no-store"]
        assert %{"data" => revisions} = json_response(revs_conn, 200)
        assert length(revisions) == 2

        assert Enum.all?(
                 revisions,
                 &(&1["content_document_id"] == created["content_document_id"])
               )

        rev_id = hd(revisions)["id"]

        rev_conn =
          get(conn, "#{prefix}/#{book_id}/documents/#{created["id"]}/revisions/#{rev_id}")

        assert get_resp_header(rev_conn, "cache-control") == ["no-store"]
        assert %{"data" => rev} = json_response(rev_conn, 200)
        assert rev["content_document_id"] == created["content_document_id"]
      end
    end

    test "knowledge-library detail returns top-level detail.content_document_id and revisions support cross-version replay",
         %{conn: conn, owner: owner, selected: selected} do
      agent = insert(:multica_agent)
      {:ok, cred, _token} = MCPHelpers.issue(owner, agent.id, ["tool:fact-register"])

      {:ok, reg} =
        Manuscripts.register(
          {:mcp, agent.id, cred.id, MapSet.new(["tool:fact-register"])},
          :fact,
          %{
            "request_id" => "req-fact-reg-1",
            "title" => "Fact Title",
            "markdown" => "Fact body"
          }
        )

      fact_id = reg["id"]
      fact = Repo.get!(Fact, fact_id)
      assert reg["content_document_id"] == fact.document_id

      # Confirm revision so effective detail is visible
      conn
      |> post("/api/v1/facts/#{fact_id}/confirm", %{
        revision_id: reg["revision_id"],
        expected_current_revision_id: nil
      })
      |> json_response(200)

      # Effective list: records[] has NO content_document_id
      eff_list = conn |> get("/api/v1/knowledge-library", %{tab: "fact"}) |> json_response(200)
      assert Map.has_key?(eff_list, "records")
      refute Map.has_key?(eff_list, "data")
      refute Enum.any?(eff_list["records"], &Map.has_key?(&1, "content_document_id"))

      # Effective detail: top-level detail.content_document_id (no data wrapper)
      eff_detail =
        conn
        |> get("/api/v1/knowledge-library", %{tab: "fact", id: fact_id})
        |> json_response(200)

      refute Map.has_key?(eff_detail, "data")
      assert eff_detail["detail"]["content_document_id"] == fact.document_id

      # Management detail also has top-level detail.content_document_id
      mgmt_detail =
        conn
        |> get("/api/v1/knowledge-library", %{
          tab: "fact",
          id: fact_id,
          projection: "management"
        })
        |> json_response(200)

      assert mgmt_detail["detail"]["content_document_id"] == fact.document_id

      # Document label bound to fact.document_id is independent from fact_labels
      conn
      |> put("/api/v1/documents/#{fact.document_id}/labels/#{selected.id}", %{})
      |> json_response(200)

      assert eff_detail["labels"] == []
      assert Labels.list_for(:fact, fact_id) == {:ok, []}

      # POST /facts/:id/revisions first write + same-version replay + cross-version legacy replay
      req_id = "fact-corr-#{System.unique_integer([:positive])}"

      body = %{
        "request_id" => req_id,
        "base_revision_id" => reg["revision_id"],
        "expected_pending_revision_id" => nil,
        "title" => "Fact Title v2",
        "markdown" => "Fact body v2"
      }

      %{"data" => first} =
        conn |> post("/api/v1/facts/#{fact_id}/revisions", body) |> json_response(201)

      assert first["content_document_id"] == fact.document_id
      assert first["result"] == "submitted"

      %{"data" => replayed} =
        conn |> post("/api/v1/facts/#{fact_id}/revisions", body) |> json_response(200)

      assert replayed["result"] == "replayed"
      assert replayed["content_document_id"] == fact.document_id

      # Simulate pre-RINTO-81 legacy stored receipt lacking content_document_id
      Repo.update_all(
        from(r in "knowledge_requests",
          where: r.operation == "fact_propose_correction" and r.request_id == ^req_id
        ),
        set: [result: Map.delete(first, "content_document_id")]
      )

      %{"data" => cross_replayed} =
        conn |> post("/api/v1/facts/#{fact_id}/revisions", body) |> json_response(200)

      assert cross_replayed["result"] == "replayed"
      assert cross_replayed["content_document_id"] == fact.document_id

      # Link a Case and verify reverse cases[] never leaks physical IDs
      case_receipt =
        conn
        |> post("/api/v1/cases", %{
          request_id: UUIDv7.generate(),
          title: "Linked Case",
          markdown: "Case text"
        })
        |> json_response(201)

      conn
      |> put("/api/v1/cases/#{case_receipt["id"]}/facts/#{fact_id}", %{})
      |> json_response(200)

      %{"data" => rev_with_cases} =
        conn
        |> get("/api/v1/facts/#{fact_id}/revisions/#{reg["revision_id"]}?include_cases=true")
        |> json_response(200)

      assert rev_with_cases["content_document_id"] == fact.document_id
      assert [linked_case] = rev_with_cases["cases"]
      assert linked_case["id"] == case_receipt["id"]
      refute Map.has_key?(linked_case, "content_document_id")
      refute Map.has_key?(linked_case, "document_id")
      refute Map.has_key?(linked_case, "document_revision_id")
      assert is_struct(owner)
    end

    test "Case POST/PATCH expose content_document_id and legacy replay handles live vs deleted Case",
         %{conn: conn} do
      req_id = UUIDv7.generate()
      payload = %{"request_id" => req_id, "title" => "Case Replay", "markdown" => "Body"}

      created = conn |> post("/api/v1/cases", payload) |> json_response(201)
      assert is_binary(created["content_document_id"])
      assert created["replayed"] == false

      # PATCH changed & unchanged both return content_document_id
      patched =
        conn
        |> patch("/api/v1/cases/#{created["id"]}", %{
          base_revision_id: created["revision_id"],
          title: "Case Replay Updated"
        })
        |> json_response(200)

      assert patched["content_document_id"] == created["content_document_id"]
      assert patched["changed"] == true

      unchanged =
        conn
        |> patch("/api/v1/cases/#{created["id"]}", %{
          base_revision_id: patched["revision_id"],
          title: "Case Replay Updated"
        })
        |> json_response(200)

      assert unchanged["content_document_id"] == created["content_document_id"]
      assert unchanged["changed"] == false

      # Simulate legacy stored receipt without content_document_id
      Repo.update_all(
        from(r in "knowledge_requests",
          where: r.operation == "case_document_register" and r.request_id == ^req_id
        ),
        set: [result: %{"id" => created["id"], "revision_id" => created["revision_id"]}]
      )

      # Live Case cross-version replay backfills content_document_id
      live_replay = conn |> post("/api/v1/cases", payload) |> json_response(201)
      assert live_replay["replayed"] == true
      assert live_replay["content_document_id"] == created["content_document_id"]

      # Permanently delete the Case
      conn
      |> put_req_header("idempotency-key", UUIDv7.generate())
      |> put("/api/v1/cases/#{created["id"]}/pending-delete", %{})
      |> json_response(200)

      %{"impact_version" => version} =
        conn |> get("/api/v1/cases/#{created["id"]}/deletion-impact") |> json_response(200)

      assert response(
               delete(conn, "/api/v1/cases/#{created["id"]}?expected_impact=#{version}"),
               204
             ) == ""

      # Deleted Case cross-version replay preserves original receipt omitting content_document_id, no 500, no recreate
      deleted_replay = conn |> post("/api/v1/cases", payload) |> json_response(201)
      assert deleted_replay["replayed"] == true
      assert deleted_replay["id"] == created["id"]
      refute Map.has_key?(deleted_replay, "content_document_id")
      assert Repo.get(Case, created["id"]) == nil
    end
  end
end
