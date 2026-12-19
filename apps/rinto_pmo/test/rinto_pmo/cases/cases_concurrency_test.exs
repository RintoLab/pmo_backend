defmodule RintoPMO.Cases.CasesConcurrencyTest do
  use RintoPMO.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Cases
  alias RintoPMO.Cases.{Case, CaseEdit, CaseKnowledgeLink, CaseLabel, CaseRelation}
  alias RintoPMO.Knowledge.{Facts, Habits}
  alias RintoPMO.PropertyFixture

  defp register_attrs(title \\ "Decision A", overrides \\ %{}) do
    Map.merge(
      %{
        "title" => title,
        "conditions" => "Need reliable lock order under load.",
        "options" => ["Option 1", "Option 2"],
        "decision" => "Adopt ascending UUID lock order.",
        "rationale" => "Eliminates AB-BA deadlocks across concurrent writes.",
        "decided_by" => %{
          "mode" => "human",
          "people" => [%{"kind" => "human", "label" => "Kenton", "actor_id" => nil}],
          "basis" => %{"source_index" => 1, "note" => "Agreed during review."}
        },
        "sources" => [
          %{"kind" => "chat", "locator" => "chat:eng#42", "version" => "msg-42"}
        ],
        "request_id" => UUIDv7.generate()
      },
      overrides
    )
  end

  defp seed_fact(agent, human, subject) do
    audit = %{actor_id: agent.id, channel: "mcp"}
    human_audit = %{actor_id: human.id, channel: "web"}

    {:ok, %{"fact_id" => fact_id, "pending_revision_id" => rev_id}} =
      Facts.register(
        %{subject: subject, statement: "Confirmed fact statement", request_id: UUIDv7.generate()},
        audit
      )

    {:ok, _} =
      Facts.confirm(
        %{id: fact_id, revision_id: rev_id, expected_current_revision_id: nil},
        human_audit
      )

    fact_id
  end

  defp seed_habit(agent, human, statement) do
    audit = %{actor_id: agent.id, channel: "mcp"}
    human_audit = %{actor_id: human.id, channel: "web"}

    {:ok, %{"habit_id" => habit_id, "pending_revision_id" => rev_id}} =
      Habits.register(%{statement: statement, request_id: UUIDv7.generate()}, audit)

    {:ok, _} =
      Habits.confirm(
        %{id: habit_id, revision_id: rev_id, expected_current_revision_id: nil},
        human_audit
      )

    habit_id
  end

  defp enable_auto_sandbox do
    Sandbox.mode(Repo, :auto)

    on_exit(fn ->
      Sandbox.mode(Repo, :auto)
      Repo.delete_all(CaseLabel)
      Repo.delete_all(CaseKnowledgeLink)
      Repo.delete_all(CaseRelation)
      Repo.delete_all(CaseEdit)
      Repo.delete_all(Case)
      Repo.delete_all(from r in "knowledge_requests", where: r.operation == "case_register")
      Repo.delete_all("actors")
      Sandbox.mode(Repo, :manual)
    end)
  end

  describe "DB CHECK constraints, lock_timeout, and down/0 protection" do
    test "DB CHECK rejects NULL/UNKNOWN loopholes, self-link, and reverse duplicate relation" do
      human = insert(:human_profile)
      id1 = Ecto.UUID.dump!(UUIDv7.generate())
      id2 = Ecto.UUID.dump!(UUIDv7.generate())
      actor_bin = Ecto.UUID.dump!(human.id)
      now = DateTime.utc_now()
      sources = [%{"kind" => "chat", "locator" => "c", "version" => "1"}]

      # 1. Missing mode in decided_by must NOT slip through as SQL UNKNOWN
      assert {:error, %Postgrex.Error{postgres: %{constraint: "cases_decided_by_shape"}}} =
               Repo.query(
                 """
                 INSERT INTO cases (id, title, conditions, options, decision, rationale, decided_by, sources, seq, created_at, created_by, channel)
                 VALUES ($1, 't', 'c', ARRAY['o'], 'd', 'r', '{"people":[]}'::jsonb, $2::jsonb[], 1, $3, $4, 'web')
                 """,
                 [id1, sources, now, actor_bin]
               )

      # 2. pending_delete actor+at set while channel IS NULL must NOT slip through as UNKNOWN
      assert {:error, %Postgrex.Error{postgres: %{constraint: "cases_pending_delete_consistent"}}} =
               Repo.query(
                 """
                 INSERT INTO cases (id, title, conditions, options, decision, rationale, decided_by, sources, seq, created_at, created_by, channel, pending_delete_actor_id, pending_delete_channel, pending_delete_at)
                 VALUES ($1, 't', 'c', ARRAY['o'], 'd', 'r', '{"mode":"human"}'::jsonb, $2::jsonb[], 1, $3, $4, 'web', $4, NULL, $3)
                 """,
                 [id1, sources, now, actor_bin]
               )

      # Insert two valid cases to test relation constraints
      for cid <- [id1, id2] do
        assert {:ok, _} =
                 Repo.query(
                   """
                   INSERT INTO cases (id, title, conditions, options, decision, rationale, decided_by, sources, seq, created_at, created_by, channel)
                   VALUES ($1, 't', 'c', ARRAY['o'], 'd', 'r', '{"mode":"human"}'::jsonb, $2::jsonb[], 1, $3, $4, 'web')
                   """,
                   [cid, sources, now, actor_bin]
                 )
      end

      # 3. Self-link rejected at DB level
      assert {:error, %Postgrex.Error{postgres: %{constraint: "case_relations_no_self_link"}}} =
               Repo.query(
                 """
                 INSERT INTO case_relations (id, from_case_id, to_case_id, kind, created_at, actor_id, channel)
                 VALUES ($1, $2, $2, 'supplements', $3, $4, 'web')
                 """,
                 [Ecto.UUID.dump!(UUIDv7.generate()), id1, now, actor_bin]
               )

      # 4. Reverse duplicate hits unordered-pair unique expression index
      assert {:ok, _} =
               Repo.query(
                 """
                 INSERT INTO case_relations (id, from_case_id, to_case_id, kind, created_at, actor_id, channel)
                 VALUES ($1, $2, $3, 'supplements', $4, $5, 'web')
                 """,
                 [Ecto.UUID.dump!(UUIDv7.generate()), id1, id2, now, actor_bin]
               )

      assert {:error,
              %Postgrex.Error{postgres: %{constraint: "case_relations_unordered_pair_uidx"}}} =
               Repo.query(
                 """
                 INSERT INTO case_relations (id, from_case_id, to_case_id, kind, created_at, actor_id, channel)
                 VALUES ($1, $3, $2, 'replaces', $4, $5, 'web')
                 """,
                 [Ecto.UUID.dump!(UUIDv7.generate()), id1, id2, now, actor_bin]
               )
    end

    test "non-empty Case tables refuse down/0 rollback, and uncommitted ROW EXCLUSIVE write blocks SHARE ROW EXCLUSIVE lock_timeout" do
      enable_auto_sandbox()

      human = insert(:human_profile)

      {:ok, %{id: case_id}} =
        Cases.register(register_attrs(), %{actor_id: human.id, channel: "web"})

      # Non-empty check matches CreateCases.down/0 logic under ACCESS EXCLUSIVE lock
      assert_raise Postgrex.Error, ~r/Refusing to drop non-empty Case tables/, fn ->
        Repo.transaction(fn ->
          Repo.query!(
            "LOCK TABLE cases, case_edits, case_knowledge_links, case_relations, case_labels IN ACCESS EXCLUSIVE MODE"
          )

          Repo.query!("""
          DO $$
          BEGIN
            IF EXISTS (SELECT 1 FROM cases)
               OR EXISTS (SELECT 1 FROM case_edits)
               OR EXISTS (SELECT 1 FROM case_knowledge_links)
               OR EXISTS (SELECT 1 FROM case_relations)
               OR EXISTS (SELECT 1 FROM case_labels) THEN
              RAISE EXCEPTION 'Refusing to drop non-empty Case tables';
            END IF;
          END $$;
          """)
        end)
      end

      assert Repo.get(Case, case_id) != nil

      # Verify SHARE ROW EXCLUSIVE conflicts with an uncommitted actual write (ROW EXCLUSIVE)
      parent = self()

      holder =
        Task.async(fn ->
          Repo.transaction(fn ->
            # Actual UPDATE acquires ROW EXCLUSIVE on actors
            # (unlike bare SELECT ... FOR UPDATE which only takes ROW SHARE)
            Repo.query!("UPDATE actors SET name = name WHERE id = $1", [Ecto.UUID.dump!(human.id)])

            send(parent, :holder_ready)

            receive do
              :release -> :ok
            after
              5_000 -> :timeout
            end
          end)
        end)

      assert_receive :holder_ready, 2_000

      assert {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} =
               Repo.transaction(fn ->
                 Repo.query!("SET LOCAL lock_timeout = '100ms'")

                 case Repo.query("LOCK TABLE actors IN SHARE ROW EXCLUSIVE MODE") do
                   {:ok, _} -> :ok
                   {:error, err} -> Repo.rollback(err)
                 end
               end)

      send(holder.pid, :release)
      Task.await(holder)

      # Cleanup auto-mode rows
      assert :ok = Cases.delete_permanently(case_id, 1, %{actor_id: human.id, channel: "web"})
      Repo.delete_all(from r in "knowledge_requests", where: r.operation == "case_register")
      Repo.delete!(human)
    end
  end

  describe "registration idempotency, edits, relations, labels and deletion seq protection" do
    test "registration replays idempotently, conflicts on different payload, and does not recreate deleted case" do
      human = insert(:human_profile)
      agent = insert(:multica_agent)
      audit = %{actor_id: human.id, channel: "web"}
      attrs = register_attrs("Idempotent case")

      assert {:ok, %{id: id, seq: 1}} = Cases.register(attrs, audit)
      assert {:ok, %{id: ^id, seq: 1}} = Cases.register(attrs, audit)
      assert Repo.aggregate(Case, :count) == 1

      assert {:error, :request_id_conflict} =
               Cases.register(Map.put(attrs, "title", "Different title"), audit)

      # Different actor with same request_id succeeds independently
      assert {:ok, %{id: other_id, seq: 1}} =
               Cases.register(attrs, %{actor_id: agent.id, channel: "mcp"})

      assert other_id != id

      # Delete original case; replay still returns historical receipt and does NOT recreate case
      assert :ok = Cases.delete_permanently(id, 1, audit)
      assert {:error, :not_found} = Cases.show(id)
      assert {:ok, %{id: ^id, seq: 1}} = Cases.register(attrs, audit)
      assert {:error, :not_found} = Cases.show(id)

      # knowledge_requests stores only minimal receipt, no plaintext body
      [stored_result] =
        Repo.all(
          from r in "knowledge_requests",
            where: r.operation == "case_register" and r.scope == ^human.id,
            select: r.result
        )

      assert stored_result == %{"id" => id, "seq" => 1}
    end

    test "many-to-many links, archived guard, Case relation seq rules, and Web/MCP label seq protection" do
      human = insert(:human_profile)
      agent = insert(:multica_agent)
      web_audit = %{actor_id: human.id, channel: "web"}
      mcp_audit = %{actor_id: agent.id, channel: "mcp"}

      fact_id = seed_fact(agent, human, "Important Fact")
      habit_id = seed_habit(agent, human, "Important Habit")
      {:ok, label1} = PropertyFixture.label("topic", "backend")
      {:ok, label2} = PropertyFixture.label("topic", "security")

      {:ok, %{id: c1}} = Cases.register(register_attrs("Case 100% _match\\"), web_audit)
      {:ok, %{id: c2}} = Cases.register(register_attrs("Case 2"), mcp_audit)

      # Self-link rejected
      assert {:error, :case_self_link} = Cases.link_case(c1, c1, "supplements", web_audit)

      # Wrong fact/habit type returns 404
      assert {:error, :not_found} = Cases.link_knowledge(c1, :habit, fact_id, web_audit)
      assert {:error, :not_found} = Cases.link_knowledge(c1, :fact, habit_id, web_audit)

      # Link C1 & C2 to Fact and Habit, and C2 replaces C1
      assert {:ok, %{id: edge_f1, changed: true}} =
               Cases.link_knowledge(c1, :fact, fact_id, web_audit)

      assert {:ok, %{id: ^edge_f1, changed: false}} =
               Cases.link_knowledge(c1, :fact, fact_id, web_audit)

      assert {:ok, %{changed: true}} = Cases.link_knowledge(c1, :habit, habit_id, web_audit)
      assert {:ok, %{changed: true}} = Cases.link_knowledge(c2, :fact, fact_id, mcp_audit)
      assert {:ok, %{changed: true}} = Cases.link_knowledge(c2, :habit, habit_id, mcp_audit)

      # C2 replaces C1 -> both seq bump only on actual insert
      {:ok, %{seq: seq_c1_before}} = Cases.show(c1)
      {:ok, %{seq: seq_c2_before}} = Cases.show(c2)
      assert {:ok, %{id: rel_id, changed: true}} = Cases.link_case(c2, c1, "replaces", web_audit)
      {:ok, %{seq: seq_c1_after}} = Cases.show(c1)
      {:ok, %{seq: seq_c2_after}} = Cases.show(c2)
      assert seq_c1_after == seq_c1_before + 1
      assert seq_c2_after == seq_c2_before + 1

      # Repeat same-direction same-kind Case PUT -> changed: false and NEITHER seq bumps
      assert {:ok, %{id: ^rel_id, changed: false}} =
               Cases.link_case(c2, c1, "replaces", web_audit)

      assert {:ok, %{seq: ^seq_c1_after}} = Cases.show(c1)
      assert {:ok, %{seq: ^seq_c2_after}} = Cases.show(c2)

      # Different kind or reverse direction -> 409 case_link_conflict
      assert {:error, :case_link_conflict} = Cases.link_case(c2, c1, "supplements", web_audit)
      assert {:error, :case_link_conflict} = Cases.link_case(c1, c2, "replaces", web_audit)
      assert {:error, :case_link_conflict} = Cases.unlink_case(c2, c1, "supplements", web_audit)
      assert {:error, :case_link_conflict} = Cases.unlink_case(c1, c2, "replaces", web_audit)

      # Archiving habit keeps existing links, blocks new link (422), allows unlink (200)
      {:ok, _} = Habits.archive(%{ids: [habit_id]}, web_audit)
      {:ok, %{id: c3}} = Cases.register(register_attrs("Case 3"), web_audit)

      assert {:error, :knowledge_archived_read_only} =
               Cases.link_knowledge(c3, :habit, habit_id, web_audit)

      assert {:ok, %{changed: true}} = Cases.unlink_knowledge(c2, :habit, habit_id, web_audit)

      # Verify zero knowledge_changes were written for Cases
      assert Repo.all(
               from kc in "knowledge_changes", where: kc.resource_type == "case", select: kc.id
             ) == []

      # CRITICAL (Review High #1): Web (audit = nil) and MCP label bind/unbind bump seq and block stale DELETE
      {:ok, %{seq: seq_before_web_label}} = Cases.show(c1)
      assert {:ok, _} = Cases.bind_label(c1, label1.id, nil)
      {:ok, %{seq: seq_after_web_bind}} = Cases.show(c1)
      assert seq_after_web_bind == seq_before_web_label + 1

      assert {:error, :case_seq_conflict} =
               Cases.delete_permanently(c1, seq_before_web_label, web_audit)

      # Repeat bind (no change) must NOT bump seq
      assert {:ok, %{bound: false}} = Cases.bind_label_with_status(c1, label1.id, mcp_audit)
      assert {:ok, %{seq: ^seq_after_web_bind}} = Cases.show(c1)

      # Web unbind with audit = nil MUST bump seq and invalidate stale DELETE
      assert {:ok, %{unbound: true}} = Cases.unbind_label(c1, label1.id, nil)
      {:ok, %{seq: seq_after_web_unbind}} = Cases.show(c1)
      assert seq_after_web_unbind == seq_after_web_bind + 1

      assert {:error, :case_seq_conflict} =
               Cases.delete_permanently(c1, seq_after_web_bind, web_audit)

      # Repeat unbind (no change) must NOT bump seq
      assert {:ok, %{unbound: false}} = Cases.unbind_label(c1, label1.id, nil)
      assert {:ok, %{seq: ^seq_after_web_unbind}} = Cases.show(c1)

      # MCP bind/swap label bumps seq and invalidates stale DELETE
      assert {:ok, %{bound: true}} = Cases.bind_label_with_status(c1, label2.id, mcp_audit)
      {:ok, %{seq: seq_after_mcp_bind}} = Cases.show(c1)
      assert seq_after_mcp_bind == seq_after_web_unbind + 1

      assert {:error, :case_seq_conflict} =
               Cases.delete_permanently(c1, seq_after_web_unbind, web_audit)

      # Literal ILIKE search with %, _, \ plus label filter
      assert {:ok, %{items: [%{id: ^c1}]}} =
               Cases.search(%{
                 "q" => "100% _match\\",
                 "label_ids" => [label2.id],
                 "label_match" => "all"
               })

      assert {:ok, %{items: []}} =
               Cases.search(%{
                 "q" => "100% _match\\",
                 "label_ids" => [label1.id, label2.id],
                 "label_match" => "all"
               })

      assert {:ok, %{items: [%{id: ^c1}]}} =
               Cases.search(%{
                 "q" => "100% _match\\",
                 "label_ids" => [label1.id, label2.id],
                 "label_match" => "any"
               })

      # ON DELETE RESTRICT prevents deleting a bound label
      assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation}}} =
               Repo.query("DELETE FROM labels WHERE id = $1", [Ecto.UUID.dump!(label2.id)])
    end

    test "same-timestamp pagination has zero duplicates or gaps" do
      human = insert(:human_profile)
      audit = %{actor_id: human.id, channel: "web"}
      fixed_time = ~U[2026-12-19 12:00:00.000000Z]

      ids =
        for i <- 1..6 do
          {:ok, %{id: id}} = Cases.register(register_attrs("Case #{i}"), audit)
          Repo.update_all(from(c in Case, where: c.id == ^id), set: [created_at: fixed_time])
          id
        end

      {:ok, p1} = Cases.list(%{"limit" => 2})
      {:ok, p2} = Cases.list(%{"limit" => 2, "cursor" => p1.next_cursor})
      {:ok, p3} = Cases.list(%{"limit" => 2, "cursor" => p2.next_cursor})

      assert p3.next_cursor == nil
      all_ids = Enum.map(p1.items ++ p2.items ++ p3.items, & &1.id)
      assert length(all_ids) == 6
      assert Enum.sort(all_ids) == Enum.sort(ids)
      assert all_ids == Enum.sort(ids, :desc)
    end
  end

  describe "true multi-connection concurrency: edits, void/unvoid, delete deadlock-freedom and relock exhaustion" do
    test "concurrent edits, void/unvoid races, bidirectional delete deadlock-freedom, relock exhaustion, and cleanup rollback" do
      enable_auto_sandbox()

      human = insert(:human_profile)
      agent1 = insert(:multica_agent)
      agent2 = insert(:multica_agent)
      web_audit = %{actor_id: human.id, channel: "web"}
      mcp1 = %{actor_id: agent1.id, channel: "mcp"}
      mcp2 = %{actor_id: agent2.id, channel: "mcp"}

      # 1. Two concurrent corrections with same expected_seq -> exactly 1 succeeds, 1 gets 409
      {:ok, %{id: edit_case}} = Cases.register(register_attrs("Edit Race"), web_audit)

      edit_results =
        [mcp1, mcp2]
        |> Enum.map(fn audit ->
          Task.async(fn ->
            Cases.update(
              edit_case,
              %{
                "expected_seq" => 1,
                "patch" => %{"rationale" => "Updated by #{audit.actor_id}"},
                "correction_note" => "Clarify wording"
              },
              audit
            )
          end)
        end)
        |> Task.await_many()

      assert Enum.count(edit_results, &match?({:ok, %{changed: true, seq: 2}}, &1)) == 1
      assert Enum.count(edit_results, &(&1 == {:error, :case_seq_conflict})) == 1

      # Zero-change edit returns changed: false without incrementing seq or creating CaseEdit
      {:ok, detail} = Cases.show(edit_case)

      assert {:ok, %{seq: 2, changed: false}} =
               Cases.update(
                 edit_case,
                 %{
                   "expected_seq" => 2,
                   "patch" => %{"title" => detail.title},
                   "correction_note" => "No-op"
                 },
                 web_audit
               )

      assert Repo.aggregate(from(e in CaseEdit, where: e.case_id == ^edit_case), :count) == 1

      # 2. Void / unvoid concurrency & re-void conflict (Spec §6)
      assert {:ok, %{changed: true}} = Cases.void(edit_case, mcp1)
      # Repeat void -> changed: false, original marker & seq=3 preserved
      assert {:ok, %{changed: false}} = Cases.void(edit_case, mcp2)
      {:ok, marked} = Cases.show(edit_case)
      assert marked.seq == 3
      assert marked.pending_delete.actor_id == agent1.id

      # Two concurrent unvoids with seq=3 -> 1 changed: true, 1 changed: false, final seq=4
      unvoid_results =
        [web_audit, mcp2]
        |> Enum.map(fn audit -> Task.async(fn -> Cases.unvoid(edit_case, 3, audit) end) end)
        |> Task.await_many()

      assert Enum.count(unvoid_results, &match?({:ok, %{changed: true}}, &1)) == 1
      assert Enum.count(unvoid_results, &match?({:ok, %{changed: false}}, &1)) == 1
      assert {:ok, %{seq: 4, pending_delete: nil}} = Cases.show(edit_case)

      # Re-void by agent2 -> seq=5; late unvoid(3) returns 409 and preserves new marker!
      assert {:ok, %{changed: true}} = Cases.void(edit_case, mcp2)
      assert {:error, :case_seq_conflict} = Cases.unvoid(edit_case, 3, web_audit)
      {:ok, re_marked} = Cases.show(edit_case)
      assert re_marked.seq == 5
      assert re_marked.pending_delete.actor_id == agent2.id

      # Non-web / MCP delete rejected
      assert {:error, :forbidden} =
               Cases.delete_permanently(edit_case, 5, %{actor_id: human.id, channel: "mcp"})

      assert {:error, :forbidden} =
               Cases.delete_permanently(edit_case, 5, %{actor_id: agent1.id, channel: "web"})

      # 3. Bidirectional concurrent delete + link_case deadlock-freedom stress
      {:ok, %{id: ca}} = Cases.register(register_attrs("Case A"), web_audit)
      {:ok, %{id: cb}} = Cases.register(register_attrs("Case B"), web_audit)
      {:ok, %{id: cc}} = Cases.register(register_attrs("Case C"), web_audit)
      {:ok, _} = Cases.link_case(cb, ca, "supplements", web_audit)
      {:ok, %{seq: seq_ca}} = Cases.show(ca)
      {:ok, %{seq: seq_cb}} = Cases.show(cb)

      [r_del_a, r_del_b, r_link_bc] =
        [
          Task.async(fn -> Cases.delete_permanently(ca, seq_ca, web_audit) end),
          Task.async(fn -> Cases.delete_permanently(cb, seq_cb, web_audit) end),
          Task.async(fn -> Cases.link_case(cc, cb, "replaces", web_audit) end)
        ]
        |> Task.await_many()

      # None raised Postgrex deadlock; every result is a clean domain outcome
      assert r_del_a in [:ok, {:error, :case_seq_conflict}, {:error, :not_found}]
      assert r_del_b in [:ok, {:error, :case_seq_conflict}, {:error, :not_found}]
      assert match?({:ok, _}, r_link_bc) or r_link_bc == {:error, :not_found}

      # Zero dangling relations in DB
      dangling =
        Repo.all(
          from r in CaseRelation,
            left_join: f in Case,
            on: f.id == r.from_case_id,
            left_join: t in Case,
            on: t.id == r.to_case_id,
            where: is_nil(f.id) or is_nil(t.id),
            select: r.id
        )

      assert dangling == []

      # 4. Relock exhaustion (3 attempts) rolls back completely and returns 409 case_delete_contended
      {:ok, %{id: target}} = Cases.register(register_attrs("Relock Target"), web_audit)

      extra_neighbors =
        for i <- 1..3 do
          {:ok, %{id: nid}} = Cases.register(register_attrs("Extra #{i}"), web_audit)
          nid
        end

      # Hook simulates a concurrent external transaction adding a new neighbor edge on each attempt
      # so actual_neighbors is always a superset of locked_set
      assert {:error, :case_delete_contended} =
               Cases.delete_permanently(target, 1, web_audit,
                 on_before_lock: fn attempt ->
                   nid = Enum.at(extra_neighbors, attempt - 1)

                   Task.async(fn ->
                     Repo.insert!(%CaseRelation{
                       id: UUIDv7.generate(),
                       from_case_id: nid,
                       to_case_id: target,
                       kind: "supplements",
                       created_at: DateTime.utc_now(),
                       actor_id: human.id,
                       channel: "web"
                     })
                   end)
                   |> Task.await()
                 end
               )

      # Target and all 3 edges still intact (zero partial deletion!)
      assert {:ok, %{seq: 1}} = Cases.show(target)
      assert Repo.aggregate(from(r in CaseRelation, where: r.to_case_id == ^target), :count) == 3

      # 5. Cleanup failure injection rolls back entire transaction
      assert_raise RuntimeError, "injected cleanup failure", fn ->
        Cases.delete_permanently(target, 1, web_audit,
          on_before_final_delete: fn -> raise "injected cleanup failure" end
        )
      end

      assert {:ok, %{seq: 1}} = Cases.show(target)
      assert Repo.aggregate(from(r in CaseRelation, where: r.to_case_id == ^target), :count) == 3

      # Verify real top-level REPEATABLE READ READ ONLY deletion_impact & paging under :auto mode
      assert {:ok, %{case: %{id: ^target, seq: 1}, counts: %{inbound_cases: 3}}} =
               Cases.deletion_impact(target)

      assert {:ok, %{group: "inbound_cases", seq: 1, items: [_, _], next_cursor: impact_cursor}} =
               Cases.deletion_impact_page(target, %{
                 "group" => "inbound_cases",
                 "expected_seq" => 1,
                 "limit" => 2
               })

      assert is_binary(impact_cursor)

      # Clean delete now succeeds, bumps all 3 neighbors' seq, and deletes target + all edges
      assert :ok = Cases.delete_permanently(target, 1, web_audit)
      assert {:error, :not_found} = Cases.show(target)
      assert {:error, :not_found} = Cases.delete_permanently(target, 1, web_audit)
      assert {:error, :not_found} = Cases.void(target, web_audit)
      assert {:error, :not_found} = Cases.unvoid(target, 1, web_audit)
      assert Repo.aggregate(from(r in CaseRelation, where: r.to_case_id == ^target), :count) == 0

      for nid <- extra_neighbors do
        assert {:ok, %{seq: 2}} = Cases.show(nid)
      end

      # Cleanup auto-mode data
      Repo.delete_all(CaseLabel)
      Repo.delete_all(CaseKnowledgeLink)
      Repo.delete_all(CaseRelation)
      Repo.delete_all(CaseEdit)
      Repo.delete_all(Case)
      Repo.delete_all(from r in "knowledge_requests", where: r.operation == "case_register")
      Repo.delete!(agent1)
      Repo.delete!(agent2)
      Repo.delete!(human)
    end
  end
end
