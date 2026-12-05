defmodule RintoPMOWeb.MCP.KnowledgeLifecycleTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import Ecto.Query
  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Fact, Habits, Skill}
  alias RintoPMO.{MCPCredentials, Repo}
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  test "a granted non-creator acts as themselves; approving a stale habit never confirms its draft",
       context do
    id = register_habit("habit", "H1")
    owner = context.current_actor.id
    other = insert(:multica_agent)

    {:ok, _, token} =
      MCPCredentials.issue(
        context.human_actor,
        other.id,
        ~w(tool:habit_update tool:habit_confirm)
      )

    caller = %{"authorization" => "Bearer " <> token}
    input = %{"id" => id, "body" => "H2", "expected_content_seq" => 1}

    assert {:ok, %{actor_id: ^owner, content_seq: 2, confirmed: false}} =
             call(All, "habit_update", input, caller)

    assert refusal!(call(All, "habit_confirm", seq(id, 1), caller)) =~
             "knowledge_content_conflict"

    assert Repo.get!(Fact, id).current_revision_id == nil

    {:ok, _, read_token} =
      MCPCredentials.issue(context.human_actor, other.id, ["tool:habit_show"])

    assert {:error, %FastestMCP.Error{}} =
             call(All, "habit_confirm", seq(id, 2), %{"authorization" => "Bearer #{read_token}"})

    assert is_nil(Repo.get!(Fact, id).current_revision_id)

    assert {:ok, %{status: "confirmed", confirmed_by: confirmer, confirmed_at: at}} =
             call(All, "habit_confirm", seq(id, 2), caller)

    assert confirmer == other.id

    assert {:ok, %{status: "already_confirmed", confirmed_at: ^at}} =
             call(All, "habit_confirm", seq(id, 2))

    assert %{"detail" => %{"id" => ^id}, "changes" => changes} =
             get(authenticate(build_conn()), "/api/v1/knowledge-library?tab=habit&id=#{id}")
             |> json_response(200)

    assert Enum.map(changes, &{&1["action"], &1["operator_id"]}) ==
             [{"confirmed", other.id}, {"edited", other.id}, {"created", owner}]

    assert ["confirmed", "created", "edited"] ==
             Enum.sort(Enum.map(receipts(id), & &1.payload["change"]))
  end

  test "hidden habit_update keeps the latest-sequence check but inherits from the confirmed revision",
       %{current_actor: actor} do
    audit = %{actor_id: actor.id, channel: "mcp"}

    assert {:ok, %{"habit_id" => id, "pending_revision_id" => a}} =
             Habits.register(
               %{
                 subject: "A title",
                 statement: "A",
                 applies_to: "A scope",
                 evidence: "A basis",
                 request_id: "initial"
               },
               audit
             )

    assert {:ok, _} =
             Habits.confirm(%{id: id, revision_id: a, expected_current_revision_id: nil}, audit)

    assert {:ok, %{"revision_id" => b}} =
             Habits.propose(
               %{
                 id: id,
                 base_revision_id: a,
                 subject: "B title",
                 statement: "B",
                 applies_to: "B scope",
                 evidence: "B basis",
                 request_id: "replacement"
               },
               audit
             )

    assert {:ok, _} = Habits.reject(%{id: id, revision_id: b}, audit)

    assert refusal!(call(All, "habit_update", Map.put(seq(id, 1), "body", "B"))) =~
             "knowledge_content_conflict"

    assert {:ok, []} = Habits.list_candidates()

    assert {:ok, %{id: ^id, body: "B", content_seq: 3, confirmed: false}} =
             call(All, "habit_update", Map.put(seq(id, 2), "body", "B"))

    assert {:ok,
            [
              %{
                habit_id: ^id,
                base_revision_id: ^a,
                subject: "A title",
                statement: "B",
                applies_to: "A scope",
                evidence: "A basis"
              }
            ]} =
             Habits.list_candidates()

    assert {:ok, %{revision_id: ^a, statement: "A"}} = Habits.show(%{id: id})
  end

  test "hidden habit_update resubmits a rejected first revision without inheriting its fields",
       %{current_actor: actor} do
    audit = %{actor_id: actor.id, channel: "mcp"}

    assert {:ok, %{"habit_id" => id, "pending_revision_id" => rejected}} =
             Habits.register(
               %{
                 subject: "Old title",
                 statement: "Same body",
                 applies_to: "Old scope",
                 evidence: "Old basis",
                 request_id: "initial"
               },
               audit
             )

    assert {:ok, _} = Habits.reject(%{id: id, revision_id: rejected}, audit)

    assert {:ok, %{id: ^id, body: "Same body", content_seq: 2, confirmed: false}} =
             call(All, "habit_update", Map.put(seq(id, 1), "body", "Same body"))

    assert {:ok,
            [
              %{
                habit_id: ^id,
                base_revision_id: nil,
                statement: "Same body",
                subject: "",
                applies_to: nil,
                evidence: nil
              }
            ]} =
             Habits.list_candidates()

    assert refusal!(call(All, "habit_update", Map.put(seq(id, 1), "body", "Stale"))) =~
             "knowledge_content_conflict"

    assert {:error, :not_found} = Habits.show(%{id: id})
  end

  test "source revision confirmation prompts only one review: it does not invalidate the approved skill" do
    h = register_habit("source", "Check A")
    assert {:ok, _} = call(All, "habit_confirm", seq(h, 1))
    attrs = %{"name" => "Verification", "body" => "Check A then B", "sources" => [source(h, 1)]}
    input = Map.put(attrs, "request_id", "S1")
    assert {:ok, %{"skill_id" => s}} = call(All, "skill_submit", input)
    assert {:ok, %{"skill_id" => ^s}} = call(All, "skill_submit", input)
    assert {:ok, []} = call(All, "skill_list", %{})
    assert {:ok, %{status: "confirmed"}} = call(All, "skill_confirm", seq(s, 1))

    assert {:ok, %{content_seq: 2, archived: false}} =
             call(All, "habit_update", Map.put(seq(h, 1), "body", "Check A and B"))

    refute Enum.any?(receipts(s), &(&1.type == "skill.source_review_needed"))
    assert {:ok, %{status: "confirmed", archived: false}} = call(All, "habit_confirm", seq(h, 2))
    assert {:ok, %{status: "already_confirmed"}} = call(All, "habit_confirm", seq(h, 2))

    assert [%{payload: %{"habit_id" => ^h, "habit_content_seq" => 2}}] =
             Enum.filter(receipts(s), &(&1.type == "skill.source_review_needed"))

    assert {:ok,
            %{
              approved: true,
              content_seq: 1,
              body: "Check A then B",
              sources: [%{review_needed: true}]
            }} =
             call(All, "skill_show", %{"id" => s})

    review = Map.merge(seq(s, 1), %{"habit_id" => h, "habit_content_seq" => 2})
    assert {:ok, %{approved: true, content_seq: 1}} = call(All, "skill_review_source", review)
    assert {:ok, %{sources: [%{review_needed: false}]}} = call(All, "skill_show", %{"id" => s})

    assert {:ok, [%{archived: true}]} =
             call(All, "habit_archive", %{"ids" => [h], "skill_id" => s})

    assert refusal!(call(All, "habit_update", Map.put(seq(h, 2), "body", "Cannot edit"))) =~
             "habit_archived"

    updated =
      Map.merge(seq(s, 1), %{attrs | "body" => "Check A, B and C", "sources" => [source(h, 2)]})

    assert {:ok, %{approved: false, content_seq: 2}} = call(All, "skill_update", updated)
    assert {:ok, []} = call(All, "skill_list", %{})
    assert refusal!(call(All, "skill_confirm", seq(s, 1))) =~ "knowledge_content_conflict"
    refute Repo.get!(Skill, s).approved_at
    assert {:ok, %{status: "confirmed"}} = call(All, "skill_confirm", seq(s, 2))
  end

  test "fact display and complete prompt use the approved revision despite a pending correction" do
    id = register_fact("fact1", "current statement", "private current evidence")
    other = register_fact("fact2", "pending new fact", "private")
    archived = register_fact("archive", "archived", "private")

    refute Map.has_key?(Repo.get!(Fact, id), :project_id)

    assert {:ok, %{id: label}} =
             call(All, "label_create", %{"name" => "topic", "value" => "release"})

    for fact <- [id, other, archived] do
      assert {:ok, %{"id" => ^label}} = call(All, "fact_label_bind", bind_args(fact, label))
    end

    assert {:ok, %{pending: [%{id: revision}]}} = call(All, "fact_show", %{"id" => id})
    approve = %{"revision_id" => revision, "expected_current_revision_id" => nil}

    assert {:error, %FastestMCP.Error{code: :invalid_params}} =
             call(All, "fact_confirm", %{"id" => id, "revision_id" => revision})

    assert %{"status" => "confirmed"} =
             post(authenticate(build_conn()), "/api/v1/facts/#{id}/confirm", approve)
             |> json_response(200)

    assert {:ok, %{status: "already_confirmed"}} =
             call(All, "fact_confirm", Map.put(approve, "id", id))

    assert refusal!(call(All, "fact_confirm", Map.put(approve, "id", other))) =~ "not_found"

    assert {:ok, %{"revision_id" => next}} =
             call(All, "fact_propose_correction", %{
               "id" => id,
               "base_revision_id" => revision,
               "statement" => "pending correction",
               "evidence" => "private correction evidence",
               "request_id" => "new"
             })

    assert {:ok, [%{id: ^archived}]} = call(All, "fact_archive", %{"ids" => [archived]})
    assert {:ok, [%{id: ^id}]} = call(All, "fact_list", filter(label, true, false))
    assert {:ok, [%{id: ^other}]} = call(All, "fact_list", filter(label, false, false))
    assert {:ok, [%{id: ^archived}]} = call(All, "fact_list", filter(label, false, true))

    assert {:ok, %{markdown: "System behavior\n\ncurrent statement", count: 1}} =
             call(All, "fact_skill_read", %{"label_id" => label})

    expected = %{
      id: id,
      revision_id: revision,
      subject: "System behavior",
      applies_to: nil,
      statement: "current statement"
    }

    assert {:ok, %{records: [^expected]}} =
             call(All, "fact_list", %{"label_id" => label, "view" => "effective"})

    assert {:ok, %{current: %{id: ^revision}, pending: [%{id: ^next}]}} =
             call(All, "fact_show", %{"id" => id})

    assert {:ok, %{unbound: true}} =
             call(All, "fact_label_unbind", %{"id" => id, "label_id" => label})

    assert {:ok, %{"id" => ^label}} = call(All, "fact_label_bind", bind_args(id, label))
    assert {:ok, %{markdown: "", count: 0}} = call(All, "fact_skill_read", %{"label_id" => label})

    assert {:ok, %{execute: true, labels: []}} = call(All, "label_cleanup", %{"execute" => true})
    assert Enum.count(receipts(id), &(&1.payload["change"] == "label_bound")) == 1
  end

  test "effective habit list requires list grant and excludes archived and pending including reference",
       %{human_actor: human, current_actor: actor} do
    id = register_habit("visible", "Check the input")
    pending = register_habit("pending", "Draft")
    archived = register_habit("archive", "Obsolete")
    assert {:ok, _} = call(All, "habit_confirm", seq(id, 1))
    assert {:ok, _} = call(All, "habit_confirm", seq(archived, 1))
    assert {:ok, [_]} = call(All, "habit_archive", %{"ids" => [archived]})

    assert {:ok, [%{id: ^pending}]} = call(All, "habit_list", %{"confirmed" => false})

    assert {:ok, %{records: [%{id: ^id, body: "Check the input", content_seq: 1} = record]}} =
             call(All, "habit_list", %{"view" => "effective"})

    assert Enum.sort(Map.keys(record)) == [:body, :content_seq, :id]

    {:ok, _, token} = MCPCredentials.issue(human, actor.id, ["tool:habit_skill_read"])
    caller = %{"authorization" => "Bearer " <> token}
    assert {:ok, %{markdown: "Check the input"}} = call(All, "habit_skill_read", %{}, caller)

    assert {:error, %FastestMCP.Error{}} =
             call(All, "habit_list", %{"view" => "effective"}, caller)
  end

  test "a human MCP token with a creation grant is still not an agent", %{human_actor: human} do
    {:ok, _, token} = MCPCredentials.issue(human, human.id, ["tool:habit_register"])

    assert refusal!(
             call(All, "habit_register", %{"body" => "rule", "request_id" => "human"}, %{
               "authorization" => "Bearer #{token}"
             })
           ) =~ "knowledge_agent_required"

    refute Repo.exists?(Fact.of_type(:habit))
  end

  defp register_habit(request, body) do
    assert {:ok, %{"habit_id" => id}} =
             call(All, "habit_register", %{"body" => body, "request_id" => request})

    id
  end

  defp register_fact(request, statement, evidence) do
    assert {:ok, %{"fact_id" => id}} = register(All, request, statement, evidence)
    assert {:ok, %{"fact_id" => ^id}} = register(All, request, statement, evidence)
    id
  end

  defp register(server, request, statement, evidence) do
    call(server, "fact_register", %{
      "subject" => "System behavior",
      "statement" => statement,
      "evidence" => evidence,
      "request_id" => request
    })
  end

  defp receipts(id) do
    Repo.all(from(r in Receipt, where: fragment("?->>'resource_id' = ?", r.payload, ^id)))
  end

  defp seq(id, version), do: %{"id" => id, "expected_content_seq" => version}

  defp source(habit, version),
    do: %{"habit_id" => habit, "content_seq" => version, "fully_covered" => true}

  defp bind_args(id, label), do: %{"id" => id, "label_id" => label, "request_id" => "bind-once"}

  defp filter(label, confirmed, archived),
    do: %{"label_id" => label, "confirmed" => confirmed, "archived" => archived}
end
