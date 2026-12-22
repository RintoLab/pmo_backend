defmodule RintoPMOWeb.MCP.KnowledgeLifecycleTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import Ecto.Query
  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.EventBus.Receipt

  alias RintoPMO.Knowledge.{
    Change,
    Fact,
    FactIndex,
    Facts,
    HabitManagement,
    Habits,
    Skill,
    Skills
  }

  alias RintoPMO.LegacyKnowledgeFixture

  alias RintoPMO.Repo
  alias RintoPMOWeb.MCP.FixtureServer, as: All
  alias RintoPMOWeb.MCPHelpers

  test "a granted non-creator acts as themselves; approving a stale habit never confirms its draft",
       context do
    id = register_habit(context.current_actor, "habit", "H1")
    owner = context.current_actor.id
    other = insert(:multica_agent)

    audit = audit(other)
    input = %{id: id, body: "H2", expected_content_seq: 1}

    assert {:ok, %{actor_id: ^owner, content_seq: 2, confirmed: false}} =
             LegacyKnowledgeFixture.update(HabitManagement, input, audit)

    assert {:error, {:knowledge_content_conflict, 2}} = HabitManagement.confirm(seq(id, 1), audit)

    assert Repo.get!(Fact, id).current_revision_id == nil

    {:ok, _, read_token} =
      MCPHelpers.issue(context.human_actor, other.id, ["tool:habit-show"])

    assert {:error, %FastestMCP.Error{}} =
             call(
               All,
               "habit-confirm",
               %{
                 "id" => id,
                 "revision_id" => Repo.get!(Fact, id).pending_revision_id,
                 "expected_current_revision_id" => nil
               },
               %{"authorization" => "Bearer #{read_token}"}
             )

    assert is_nil(Repo.get!(Fact, id).current_revision_id)

    assert {:ok, %{status: "confirmed", confirmed_by: confirmer, confirmed_at: at}} =
             HabitManagement.confirm(seq(id, 2), audit)

    assert confirmer == other.id

    assert {:ok, %{status: "already_confirmed", confirmed_at: ^at}} =
             HabitManagement.confirm(seq(id, 2), audit(context.current_actor))

    assert %{"detail" => %{"id" => ^id}, "changes" => changes} =
             get(authenticate(build_conn()), "/api/v1/knowledge-library?tab=habit&id=#{id}")
             |> json_response(200)

    assert Enum.map(changes, &{&1["action"], &1["operator_id"]}) ==
             [{"confirmed", other.id}, {"edited", other.id}]

    assert Enum.map(Change.list(:habit, id), &{&1.action, &1.operator_id}) ==
             [{"confirmed", other.id}, {"edited", other.id}, {"created", owner}]

    assert ["confirmed", "created", "edited"] ==
             Enum.sort(Enum.map(receipts(id), & &1.payload["change"]))
  end

  test "Habit management edit keeps the latest-sequence check but inherits from the confirmed revision",
       %{current_actor: actor} do
    audit = %{actor_id: actor.id, channel: "mcp"}

    assert {:ok, %{"habit_id" => id, "pending_revision_id" => a}} =
             LegacyKnowledgeFixture.register(
               Habits,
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
             LegacyKnowledgeFixture.propose(
               Habits,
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

    assert {:error, {:knowledge_content_conflict, 2}} =
             LegacyKnowledgeFixture.update(
               HabitManagement,
               Map.put(seq(id, 1), :body, "B"),
               audit
             )

    assert {:ok, []} = Habits.list_candidates()

    assert {:ok, %{id: ^id, body: "B", content_seq: 3, confirmed: false}} =
             LegacyKnowledgeFixture.update(
               HabitManagement,
               Map.put(seq(id, 2), :body, "B"),
               audit
             )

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

  test "Habit management edit resubmits a rejected first revision without inheriting its fields",
       %{current_actor: actor} do
    audit = %{actor_id: actor.id, channel: "mcp"}

    assert {:ok, %{"habit_id" => id, "pending_revision_id" => rejected}} =
             LegacyKnowledgeFixture.register(
               Habits,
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
             LegacyKnowledgeFixture.update(
               HabitManagement,
               Map.put(seq(id, 1), :body, "Same body"),
               audit
             )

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

    assert {:error, {:knowledge_content_conflict, 2}} =
             LegacyKnowledgeFixture.update(
               HabitManagement,
               Map.put(seq(id, 1), :body, "Stale"),
               audit
             )

    assert {:error, :not_found} = Habits.show(%{id: id})
  end

  test "source revision confirmation prompts only one review: it does not invalidate the approved skill",
       %{current_actor: agent} do
    audit = audit(agent)
    h = register_habit(agent, "source", "Check A")
    assert {:ok, _} = HabitManagement.confirm(seq(h, 1), audit)
    attrs = %{name: "Verification", body: "Check A then B", sources: [source(h, 1)]}
    input = Map.put(attrs, :request_id, "S1")
    assert {:ok, %{"skill_id" => s}} = Skills.submit(input, audit)
    assert {:ok, %{"skill_id" => ^s}} = Skills.submit(input, audit)
    assert [] = Skills.list(nil, false)
    assert {:ok, %{status: "confirmed"}} = Skills.confirm(seq(s, 1), audit)

    assert {:ok, %{content_seq: 2, archived: false}} =
             LegacyKnowledgeFixture.update(
               HabitManagement,
               Map.put(seq(h, 1), :body, "Check A and B"),
               audit
             )

    refute Enum.any?(receipts(s), &(&1.type == "skill.source_review_needed"))

    assert {:ok, %{status: "confirmed", archived: false}} =
             HabitManagement.confirm(seq(h, 2), audit)

    assert {:ok, %{status: "already_confirmed"}} = HabitManagement.confirm(seq(h, 2), audit)

    assert [%{payload: %{"habit_id" => ^h, "habit_content_seq" => 2}}] =
             Enum.filter(receipts(s), &(&1.type == "skill.source_review_needed"))

    assert {:ok,
            %{
              approved: true,
              content_seq: 1,
              body: "Check A then B",
              sources: [%{review_needed: true}]
            }} =
             Skills.show(s, false)

    review = Map.merge(seq(s, 1), %{habit_id: h, habit_content_seq: 2})
    assert {:ok, %{approved: true, content_seq: 1}} = Skills.review_source(review, audit)
    assert {:ok, %{sources: [%{review_needed: false}]}} = Skills.show(s, false)

    assert {:ok, [%{archived: true}]} =
             HabitManagement.archive(%{ids: [h], skill_id: s}, audit)

    assert {:error, :habit_archived} =
             LegacyKnowledgeFixture.update(
               HabitManagement,
               Map.put(seq(h, 2), :body, "Cannot edit"),
               audit
             )

    updated =
      Map.merge(seq(s, 1), %{attrs | body: "Check A, B and C", sources: [source(h, 2)]})

    assert {:ok, %{approved: false, content_seq: 2}} = Skills.update(updated, audit)
    assert [] = Skills.list(nil, false)
    assert {:error, {:knowledge_content_conflict, 2}} = Skills.confirm(seq(s, 1), audit)
    refute Repo.get!(Skill, s).approved_at
    assert {:ok, %{status: "confirmed"}} = Skills.confirm(seq(s, 2), audit)
  end

  test "fact display and complete prompt use the approved revision despite a pending correction",
       %{current_actor: agent} do
    id = register_fact("fact1", "current statement", "private current evidence")
    other = register_fact("fact2", "pending new fact", "private")
    archived = register_fact("archive", "archived", "private")

    refute Map.has_key?(Repo.get!(Fact, id), :project_id)

    assert {:ok, %{id: label}} = RintoPMO.PropertyFixture.label("topic", "release")

    for fact <- [id, other, archived] do
      assert {:ok, %{"id" => ^label}} =
               Facts.bind_label(
                 fact,
                 {:id, label},
                 Map.put(audit(agent), :request_id, "bind-once")
               )
    end

    assert {:ok, %{pending: [%{id: revision}]}} = Facts.management_show(%{id: id})
    approve = %{"revision_id" => revision, "expected_current_revision_id" => nil}

    assert {:error, %FastestMCP.Error{code: :invalid_params}} =
             call(All, "fact-confirm", %{"id" => id, "revision_id" => revision})

    assert %{"status" => "confirmed"} =
             post(authenticate(build_conn()), "/api/v1/facts/#{id}/confirm", approve)
             |> json_response(200)

    assert call(All, "fact-confirm", Map.put(approve, "id", id)) ==
             {:ok, %{status: "already_processed", fact_id: id, revision_id: revision}}

    assert Repo.get!(Fact, id).current_revision_id == revision

    assert refusal!(call(All, "fact-confirm", Map.put(approve, "id", other))) =~ "not_found"

    assert {:ok, %{"revision_id" => next}} =
             LegacyKnowledgeFixture.propose(
               Facts,
               %{
                 id: id,
                 base_revision_id: revision,
                 statement: "pending correction",
                 evidence: "private correction evidence",
                 request_id: "new"
               },
               audit(agent)
             )

    assert {:ok, [%{id: ^archived}]} = Facts.archive(%{ids: [archived]}, audit(agent))
    assert {:ok, [%{id: ^id}]} = Facts.management_list(filter(label, true, false))
    assert {:ok, [%{id: ^other}]} = Facts.management_list(filter(label, false, false))
    assert {:ok, [%{id: ^archived}]} = Facts.management_list(filter(label, false, true))

    assert {:ok, %{markdown: "System behavior\n\ncurrent statement", count: 1}} =
             FactIndex.temporary_skill(label, nil)

    expected = %{
      id: id,
      revision_id: revision,
      subject: "System behavior",
      applies_to: nil,
      statement: "current statement"
    }

    assert {:ok, [^expected]} = FactIndex.list_effective(label, nil)

    assert {:ok, %{current: %{id: ^revision}, pending: [%{id: ^next}]}} =
             Facts.management_show(%{id: id})

    assert {:ok, %{unbound: true}} =
             Facts.unbind_label(id, label, audit(agent))

    assert {:ok, %{"id" => ^label}} =
             Facts.bind_label(id, {:id, label}, Map.put(audit(agent), :request_id, "bind-once"))

    assert {:ok, %{markdown: "", count: 0}} = FactIndex.temporary_skill(label, nil)

    assert call(All, "label-list", %{}) == {:ok, %{"topic" => %{"release" => label}}}
    assert Enum.count(receipts(id), &(&1.payload["change"] == "label_bound")) == 1
  end

  test "label-list IDs can bind and filter confirmed facts" do
    [bound, _other] =
      for request <- ["bound", "other"] do
        {:ok, %{"fact_id" => id, "pending_revision_id" => revision}} =
          register_legacy(request, request, "evidence")

        assert {:ok, %{status: "confirmed"}} =
                 call(All, "fact-confirm", %{
                   "id" => id,
                   "revision_id" => revision,
                   "expected_current_revision_id" => nil
                 })

        id
      end

    {:ok, option} = RintoPMO.PropertyFixture.label("topic", "release")
    assert {:ok, catalogue} = call(All, "label-list", %{})
    label = catalogue["topic"]["release"]
    assert label == option.id

    assert {:ok, %{id: ^label}} =
             call(All, "fact-bind_label", %{"id" => bound, "label_id" => label})

    assert {:ok, [%{fact_id: ^bound}]} = call(All, "fact-list", %{"label_ids" => [label]})
  end

  test "a human MCP token with a creation grant is still not an agent", %{human_actor: human} do
    {:ok, _, token} = MCPHelpers.issue(human, human.id, ["tool:habit-register"])

    assert refusal!(
             call(
               All,
               "habit-register",
               %{"title" => "", "markdown" => "rule", "request_id" => "human"},
               %{
                 "authorization" => "Bearer #{token}"
               }
             )
           ) =~ "knowledge_agent_required"

    refute Repo.exists?(Fact.of_type(:habit))
  end

  defp audit(actor), do: %{actor_id: actor.id, channel: "mcp"}

  defp register_habit(actor, request, body) do
    assert {:ok, %{"habit_id" => id}} =
             LegacyKnowledgeFixture.register(
               HabitManagement,
               %{body: body, request_id: request, reference: nil, source: nil},
               audit(actor)
             )

    id
  end

  defp register_fact(request, statement, evidence) do
    assert {:ok, %{"fact_id" => id}} = register_legacy(request, statement, evidence)
    assert {:ok, %{"fact_id" => ^id}} = register_legacy(request, statement, evidence)
    id
  end

  defp register_legacy(request, statement, evidence) do
    LegacyKnowledgeFixture.register(
      Facts,
      %{
        subject: "System behavior",
        statement: statement,
        evidence: evidence,
        request_id: request
      },
      legacy_audit()
    )
  end

  defp receipts(id) do
    Repo.all(from(r in Receipt, where: fragment("?->>'resource_id' = ?", r.payload, ^id)))
  end

  defp seq(id, version), do: %{id: id, expected_content_seq: version}

  defp source(habit, version),
    do: %{habit_id: habit, content_seq: version, fully_covered: true}

  defp filter(label, confirmed, archived),
    do: %{label_id: label, confirmed: confirmed, archived: archived}
end
