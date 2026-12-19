defmodule RintoPMOWeb.V1.CaseControllerTest do
  use RintoPMOWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias RintoPMO.Knowledge.{Facts, Habits}
  alias RintoPMO.PropertyFixture
  alias RintoPMOWeb.MCP.Capabilities

  defp register_payload(title \\ "Case Decision", overrides \\ %{}) do
    Map.merge(
      %{
        "title" => title,
        "conditions" => "When concurrent updates race on the same decision.",
        "options" => ["Option A", "Option B"],
        "decision" => "Use optimistic seq checks.",
        "rationale" => "Avoids silent overwrites while remaining stateless.",
        "decided_by" => %{
          "mode" => "human",
          "people" => [%{"kind" => "human", "label" => "Kenton", "actor_id" => nil}],
          "basis" => %{"source_index" => 1, "note" => "Approved in review."}
        },
        "sources" => [
          %{"kind" => "chat", "locator" => "chat:core#100", "version" => "msg-100"}
        ],
        "request_id" => UUIDv7.generate()
      },
      overrides
    )
  end

  defp seed_fact(agent, human, subject, opts \\ []) do
    audit = %{actor_id: agent.id, channel: "mcp"}
    human_audit = %{actor_id: human.id, channel: "web"}

    {:ok, %{"fact_id" => fact_id, "pending_revision_id" => rev_id}} =
      Facts.register(
        %{subject: subject, statement: "Fact body for #{subject}", request_id: UUIDv7.generate()},
        audit
      )

    if Keyword.get(opts, :confirm, true) do
      {:ok, _} =
        Facts.confirm(
          %{id: fact_id, revision_id: rev_id, expected_current_revision_id: nil},
          human_audit
        )
    end

    if Keyword.get(opts, :archive, false) do
      {:ok, _} = Facts.archive(%{ids: [fact_id]}, human_audit)
    end

    fact_id
  end

  defp seed_habit(agent, human, statement, opts \\ []) do
    audit = %{actor_id: agent.id, channel: "mcp"}
    human_audit = %{actor_id: human.id, channel: "web"}

    {:ok, %{"habit_id" => habit_id, "pending_revision_id" => rev_id}} =
      Habits.register(
        %{statement: statement, request_id: UUIDv7.generate()},
        audit
      )

    if Keyword.get(opts, :confirm, true) do
      {:ok, _} =
        Habits.confirm(
          %{id: habit_id, revision_id: rev_id, expected_current_revision_id: nil},
          human_audit
        )
    end

    if Keyword.get(opts, :archive, false) do
      {:ok, _} = Habits.archive(%{ids: [habit_id]}, human_audit)
    end

    habit_id
  end

  describe "Web REST full lifecycle, error contracts, and cache/log policies" do
    test "CRUD, search literal escaping, edits, void/unvoid, links, labels, impact paging, and permanent delete",
         %{conn: conn, current_actor: human} do
      agent = insert(:multica_agent)
      {:ok, label1} = PropertyFixture.label("domain", "backend")
      {:ok, label2} = PropertyFixture.label("priority", "p0")

      fact_confirmed = seed_fact(agent, human, "Confirmed Fact")
      fact_candidate = seed_fact(agent, human, "Candidate Only Fact", confirm: false)
      habit_confirmed = seed_habit(agent, human, "Confirmed Habit")
      habit_archived = seed_habit(agent, human, "Archived Habit", archive: true)

      # 1. Register + idempotent replay + conflict + log redaction
      secret_body = "SENSITIVE_CASE_SECRET_PAYLOAD_987654"
      payload = register_payload("100% real_match Case", %{"rationale" => secret_body})

      {create_resp, log_create} =
        with_log(fn ->
          post(conn, "/api/v1/cases", payload)
        end)

      refute log_create =~ secret_body
      assert get_resp_header(create_resp, "cache-control") == ["no-store"]
      assert %{"id" => id, "seq" => 1} = json_response(create_resp, 201)

      # Idempotent replay
      assert %{"id" => ^id, "seq" => 1} =
               post(conn, "/api/v1/cases", payload) |> json_response(201)

      # Same request_id, different payload -> 409
      assert %{"error" => "request_id_conflict"} =
               post(conn, "/api/v1/cases", Map.put(payload, "title", "Different"))
               |> json_response(409)

      # Payload > 12,288 B -> 422 case_payload_too_large
      oversized = register_payload("Big", %{"rationale" => String.duplicate("x", 13_000)})

      assert %{"error" => "case_payload_too_large"} =
               post(conn, "/api/v1/cases", oversized) |> json_response(422)

      # 2. List rejects q, supports filters; Search escapes % and _ literally
      assert %{"error" => "validation_error"} =
               get(conn, "/api/v1/cases?q=100%") |> json_response(422)

      list_resp = get(conn, "/api/v1/cases?pending_delete=false")
      assert get_resp_header(list_resp, "cache-control") == ["no-store"]
      assert %{"items" => [summary]} = json_response(list_resp, 200)
      assert summary["id"] == id

      assert Enum.sort(Map.keys(summary)) ==
               ~w(conditions decision id pending_delete rationale title truncated_fields)

      # Register a second case without %/_
      %{"id" => id2} =
        post(conn, "/api/v1/cases", register_payload("1000 realXmatch Case"))
        |> json_response(201)

      assert %{"items" => [%{"id" => ^id}]} =
               get(conn, "/api/v1/cases/search?q=100%25%20real_match")
               |> json_response(200)

      assert %{"error" => "validation_error"} =
               get(conn, "/api/v1/cases/search?q=%20%20") |> json_response(422)

      # 3. Show + PATCH (with log redaction, no-op, conflict, forbidden field)
      show_resp = get(conn, "/api/v1/cases/#{id}")
      assert get_resp_header(show_resp, "cache-control") == ["no-store"]
      assert %{"id" => ^id, "seq" => 1, "pending_delete" => nil} = json_response(show_resp, 200)

      # PATCH rejects pending_delete (both top-level and inside patch)
      assert %{"error" => "validation_error"} =
               patch(conn, "/api/v1/cases/#{id}", %{
                 "expected_seq" => 1,
                 "patch" => %{"pending_delete" => true},
                 "correction_note" => "Attempt illegal pending_delete"
               })
               |> json_response(422)

      # PATCH no-op returns 200 without incrementing seq
      assert %{"id" => ^id, "seq" => 1, "changed" => false} =
               patch(conn, "/api/v1/cases/#{id}", %{
                 "expected_seq" => 1,
                 "patch" => %{"title" => "100% real_match Case"},
                 "correction_note" => "No-op correction"
               })
               |> json_response(200)

      # Real PATCH with log redaction
      secret_patch = "SENSITIVE_PATCH_SECRET_123456"

      {patch_resp, log_patch} =
        with_log(fn ->
          patch(conn, "/api/v1/cases/#{id}", %{
            "expected_seq" => 1,
            "patch" => %{"decision" => secret_patch},
            "correction_note" => "Clarified decision."
          })
        end)

      refute log_patch =~ secret_patch
      assert %{"id" => ^id, "seq" => 2, "changed" => true} = json_response(patch_resp, 200)

      # Stale expected_seq -> 409 case_seq_conflict
      assert %{"error" => "case_seq_conflict"} =
               patch(conn, "/api/v1/cases/#{id}", %{
                 "expected_seq" => 1,
                 "patch" => %{"title" => "Stale"},
                 "correction_note" => "Stale update"
               })
               |> json_response(409)

      # Edits list
      assert %{
               "items" => [
                 %{
                   "seq" => 2,
                   "changed_fields" => ["decision"],
                   "note" => "Clarified decision."
                 }
               ]
             } = get(conn, "/api/v1/cases/#{id}/edits") |> json_response(200)

      # 4. Void / Unvoid
      assert %{"id" => ^id, "changed" => true} =
               put(conn, "/api/v1/cases/#{id}/pending-delete", %{}) |> json_response(200)

      assert %{"id" => ^id, "changed" => false} =
               put(conn, "/api/v1/cases/#{id}/pending-delete", %{}) |> json_response(200)

      # Stale unvoid -> 409
      assert %{"error" => "case_seq_conflict"} =
               delete(conn, "/api/v1/cases/#{id}/pending-delete?expected_seq=2")
               |> json_response(409)

      # Extra query param on unvoid -> 422
      assert %{"error" => "validation_error"} =
               delete(conn, "/api/v1/cases/#{id}/pending-delete?expected_seq=3&extra=1")
               |> json_response(422)

      # Valid unvoid -> seq=4
      assert %{"id" => ^id, "changed" => true} =
               delete(conn, "/api/v1/cases/#{id}/pending-delete?expected_seq=3")
               |> json_response(200)

      # 5. Links (Facts, Habits, Cases) + Archived guard + Self-link + Reverse conflict + Web PeerItem
      assert %{"id" => link_f1_id, "changed" => true} =
               put(conn, "/api/v1/cases/#{id}/links/fact/#{fact_confirmed}", %{})
               |> json_response(200)

      assert is_binary(link_f1_id)

      assert %{"id" => _, "changed" => true} =
               put(conn, "/api/v1/cases/#{id}/links/fact/#{fact_candidate}", %{})
               |> json_response(200)

      assert %{"id" => _, "changed" => true} =
               put(conn, "/api/v1/cases/#{id}/links/habit/#{habit_confirmed}", %{})
               |> json_response(200)

      # Archived habit refuses new link with 422 knowledge_archived_read_only
      assert %{"error" => "knowledge_archived_read_only"} =
               put(conn, "/api/v1/cases/#{id}/links/habit/#{habit_archived}", %{})
               |> json_response(422)

      # Self-link -> 422 case_self_link
      assert %{"error" => "case_self_link"} =
               put(conn, "/api/v1/cases/#{id}/links/case/#{id}/supplements", %{})
               |> json_response(422)

      # Case-Case link + reverse conflict -> 409 case_link_conflict
      assert %{"id" => _, "changed" => true} =
               put(conn, "/api/v1/cases/#{id}/links/case/#{id2}/supplements", %{})
               |> json_response(200)

      assert %{"error" => "case_link_conflict"} =
               put(conn, "/api/v1/cases/#{id2}/links/case/#{id}/supplements", %{})
               |> json_response(409)

      # Web links return PeerItem with display_title/excerpt (knowledge) and display_title/outbound/inbound (case)
      assert %{"items" => [fact_peer | _]} =
               get(conn, "/api/v1/cases/#{id}/links?target_kind=fact")
               |> json_response(200)

      assert is_binary(fact_peer["display_title"])
      assert is_binary(fact_peer["excerpt"])

      assert %{"items" => [case_peer]} =
               get(conn, "/api/v1/cases/#{id}/links?target_kind=case")
               |> json_response(200)

      assert case_peer["target_id"] == id2
      assert case_peer["direction"] == "outbound"
      assert case_peer["kind"] == "supplements"
      assert case_peer["display_title"] == "1000 realXmatch Case"
      assert case_peer["pending_delete"] == false

      assert %{"items" => [inbound_peer]} =
               get(conn, "/api/v1/cases/#{id2}/links?target_kind=case")
               |> json_response(200)

      assert inbound_peer["target_id"] == id
      assert inbound_peer["direction"] == "inbound"

      # 6. Knowledge -> Cases endpoints (confirmed & candidate-only & include_pending_delete)
      assert %{"items" => [%{"id" => ^id}]} =
               get(conn, "/api/v1/facts/#{fact_confirmed}/cases") |> json_response(200)

      assert %{"items" => [%{"id" => ^id}]} =
               get(conn, "/api/v1/facts/#{fact_candidate}/cases") |> json_response(200)

      assert %{"items" => [%{"id" => ^id}]} =
               get(conn, "/api/v1/habits/#{habit_confirmed}/cases") |> json_response(200)

      # 7. Labels REST ({data} / 204) + seq bump protection
      %{"seq" => seq_before_label} = get(conn, "/api/v1/cases/#{id}") |> json_response(200)

      assert %{"data" => %{"id" => label1_id}} =
               put(conn, "/api/v1/cases/#{id}/labels/#{label1.id}") |> json_response(200)

      assert label1_id == label1.id

      assert %{"data" => [%{"id" => ^label1_id}]} =
               get(conn, "/api/v1/cases/#{id}/labels") |> json_response(200)

      # Old seq before label bind is now rejected on DELETE
      assert %{"error" => "case_seq_conflict"} =
               delete(conn, "/api/v1/cases/#{id}?expected_seq=#{seq_before_label}")
               |> json_response(409)

      # Bind second label and unbind it
      assert %{"data" => %{"id" => _}} =
               put(conn, "/api/v1/cases/#{id}/labels/#{label2.id}") |> json_response(200)

      assert response(delete(conn, "/api/v1/cases/#{id}/labels/#{label2.id}"), 204) == ""

      # 8. Deletion impact summary + pinned-seq group paging + 409 on concurrent mutation
      impact_resp = get(conn, "/api/v1/cases/#{id}/deletion-impact")
      assert get_resp_header(impact_resp, "cache-control") == ["no-store"]
      impact = json_response(impact_resp, 200)

      assert impact["case"]["id"] == id
      assert is_integer(impact["case"]["seq"])

      assert impact["counts"] == %{
               "facts" => 2,
               "habits" => 1,
               "outbound_cases" => 1,
               "inbound_cases" => 0,
               "labels" => 1
             }

      pinned_seq = impact["case"]["seq"]

      # Group paging with pinned expected_seq
      page1 =
        get(
          conn,
          "/api/v1/cases/#{id}/deletion-impact?group=facts&expected_seq=#{pinned_seq}&limit=1"
        )
        |> json_response(200)

      assert page1["group"] == "facts"
      assert page1["seq"] == pinned_seq
      assert length(page1["items"]) == 1
      assert is_binary(page1["next_cursor"])

      page2 =
        get(
          conn,
          "/api/v1/cases/#{id}/deletion-impact?group=facts&expected_seq=#{pinned_seq}&limit=1&cursor=#{URI.encode_www_form(page1["next_cursor"])}"
        )
        |> json_response(200)

      assert length(page2["items"]) == 1
      assert is_nil(page2["next_cursor"])

      # Invalid group / missing expected_seq -> 422
      assert %{"error" => "validation_error"} =
               get(conn, "/api/v1/cases/#{id}/deletion-impact?group=facts")
               |> json_response(422)

      assert %{"error" => "validation_error"} =
               get(
                 conn,
                 "/api/v1/cases/#{id}/deletion-impact?group=unknown&expected_seq=#{pinned_seq}"
               )
               |> json_response(422)

      # Mutating the case causes pinned-seq impact page to return 409 case_seq_conflict
      assert %{"id" => ^id, "changed" => true} =
               put(conn, "/api/v1/cases/#{id}/pending-delete", %{}) |> json_response(200)

      assert %{"error" => "case_seq_conflict"} =
               get(
                 conn,
                 "/api/v1/cases/#{id}/deletion-impact?group=facts&expected_seq=#{pinned_seq}"
               )
               |> json_response(409)

      # Fresh impact gets new seq
      fresh_impact = get(conn, "/api/v1/cases/#{id}/deletion-impact") |> json_response(200)
      final_seq = fresh_impact["case"]["seq"]
      assert final_seq == pinned_seq + 1

      # 9. Permanent DELETE validation & execution
      assert %{"error" => "validation_error"} =
               delete(conn, "/api/v1/cases/#{id}") |> json_response(422)

      assert %{"error" => "validation_error"} =
               delete(conn, "/api/v1/cases/#{id}?expected_seq=#{final_seq}&tail=1234")
               |> json_response(422)

      assert %{"error" => "case_seq_conflict"} =
               delete(conn, "/api/v1/cases/#{id}?expected_seq=#{pinned_seq}")
               |> json_response(409)

      assert response(delete(conn, "/api/v1/cases/#{id}?expected_seq=#{final_seq}"), 204) == ""

      # Repeat delete & show -> 404
      assert %{"error" => "not_found"} =
               delete(conn, "/api/v1/cases/#{id}?expected_seq=#{final_seq}")
               |> json_response(404)

      assert %{"error" => "not_found"} =
               get(conn, "/api/v1/cases/#{id}") |> json_response(404)

      # Neighbor case still exists and had its seq incremented
      neighbor = get(conn, "/api/v1/cases/#{id2}") |> json_response(200)
      assert neighbor["seq"] == 3
    end

    test "ALL MCP credentials (agent, human-delegated, full-grant) are rejected with 401 on Web Case routes including deletion-impact and delete",
         %{conn: conn, current_actor: human} do
      agent = insert(:multica_agent)

      %{"id" => id, "seq" => seq} =
        post(conn, "/api/v1/cases", register_payload()) |> json_response(201)

      all_keys =
        Capabilities.catalog()
        |> Map.values()
        |> List.flatten()
        |> Enum.map(& &1.key)
        |> Enum.uniq()

      {:ok, _cred_agent, agent_token} = RintoPMOWeb.MCPHelpers.issue(human, agent.id, all_keys)

      {:ok, _cred_human, human_mcp_token} =
        RintoPMOWeb.MCPHelpers.issue(human, human.id, all_keys)

      for token <- [agent_token, human_mcp_token, "invalid-token", nil] do
        req_conn =
          case token do
            nil -> build_conn()
            t -> put_req_header(build_conn(), "authorization", "Bearer #{t}")
          end

        assert %{"error" => "unauthorized"} =
                 get(req_conn, "/api/v1/cases/#{id}/deletion-impact") |> json_response(401)

        assert %{"error" => "unauthorized"} =
                 delete(req_conn, "/api/v1/cases/#{id}?expected_seq=#{seq}") |> json_response(401)

        assert %{"error" => "unauthorized"} =
                 get(req_conn, "/api/v1/cases/#{id}") |> json_response(401)
      end
    end
  end
end
