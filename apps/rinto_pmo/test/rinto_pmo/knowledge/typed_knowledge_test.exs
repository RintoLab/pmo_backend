defmodule RintoPMO.Knowledge.TypedKnowledgeTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.AIMock
  alias RintoPMO.Documents.{Chunk, ChunkIndex, ChunkIndexState}
  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.{Change, Fact, FactRevision, Facts, Habits, Labels, Skill, Skills}
  alias RintoPMO.LegacyKnowledgeFixture
  alias RintoPMO.Properties

  setup do
    %{audit: %{actor_id: insert(:multica_agent).id, channel: "mcp"}}
  end

  test "a lowercase rename follows all five edges without reopening closed resources", %{
    audit: audit
  } do
    {fact, _} = register(Facts, audit)
    {habit, _} = register(Habits, audit)

    skill =
      Repo.insert!(%Skill{
        actor_id: audit.actor_id,
        recorded_at: DateTime.utc_now(),
        recorded_via: %{}
      })

    req = insert(:requirement)
    doc = insert(:document)

    assert {:ok, %{id: key, options: [%{id: id}]}} =
             Properties.create_property(
               %{"name" => "Platform", "options" => [%{"value" => "Web"}]},
               audit
             )

    targets = [fact: fact, habit: habit, skill: skill.id]

    for {type, target} <- targets, _ <- 1..2 do
      assert {:ok, %{id: ^id, name: "platform", value: "web"}} =
               Labels.bind(type, target, {:id, id}, audit)
    end

    assert {:ok, _} = Labels.bind(:requirement, req.id, {:id, id})
    assert {:ok, _} = Labels.bind(:document, doc.id, {:id, id})
    Repo.update!(Ecto.Changeset.change(req, status: :done, archived_at: DateTime.utc_now()))
    Repo.update!(Ecto.Changeset.change(doc, archived_at: DateTime.utc_now()))

    assert {:ok, _} =
             Properties.update_property(
               key,
               %{
                 "name" => " Channel ",
                 "expected_lock_version" => 1,
                 "options" => [%{"id" => id, "value" => "Browser"}]
               },
               audit
             )

    for {type, target} <- [{:requirement, req.id} | targets] do
      assert {:ok, [%{id: ^id, name: "channel", value: "browser"}]} =
               Labels.list_for(type, target)
    end

    for {type, target} <- [requirement: req.id, document: doc.id] do
      assert {:error, _} = Labels.bind(type, target, {:id, id})
      assert {:error, _} = Labels.unbind(type, target, id)
    end

    for {type, target} <- targets do
      assert {:ok, %{unbound: true}} = Labels.unbind(type, target, id, audit)
      assert {:ok, %{unbound: false}} = Labels.unbind(type, target, id, audit)
      changes = Change.list(type, target) |> Enum.map(& &1.action)
      assert Enum.count(changes, &(&1 == "label_bound")) == 1
      assert Enum.count(changes, &(&1 == "label_unbound")) == 1
    end
  end

  test "every entry point scopes list, candidates, IDs, approvals and tags in a mixed library", %{
    audit: audit
  } do
    {fact, fr} = register(Facts, audit)
    {habit, hr} = register(Habits, audit)
    assert Repo.get!(Fact, fact).type == :fact
    assert Repo.get!(Fact, habit).type == :habit

    for {context, own, own_rev, other, other_rev} <- [
          {Facts, fact, fr, habit, hr},
          {Habits, habit, hr, fact, fr}
        ] do
      target = %{id: other, revision_id: other_rev}
      approve = Map.put(target, :expected_current_revision_id, nil)
      assert {:ok, [%{revision_id: ^own_rev}]} = context.list_candidates()
      assert {:error, :not_found} = context.approval(target)
      assert {:error, :not_found} = context.approval(%{id: own, revision_id: other_rev})
      assert {:error, :not_found} = context.confirm(approve, audit)
      assert {:error, :not_found} = context.reject(target, audit)

      assert {:error, :not_found} =
               LegacyKnowledgeFixture.propose(
                 context,
                 %{
                   id: other,
                   base_revision_id: other_rev,
                   request_id: "foreign",
                   statement: "Foreign"
                 },
                 audit
               )

      assert {:error, :not_found} = context.archive(%{ids: [own, other]}, audit)
      assert {:error, :not_found} = context.list_labels(other)
    end

    assert {:error, :not_found} = Facts.management_show(%{id: habit})
    assert {:ok, [%{id: ^fact}]} = Facts.management_list(%{})

    assert {:error, :not_found} =
             Facts.request_exploration(
               %{id: habit, revision_id: hr, request_id: "cross-explore", question: "Why?"},
               audit
             )

    assert {:error, :not_found} = Facts.retry_embedding(%{id: habit, revision_id: hr})

    assert {:ok, _} = confirm(Facts, fact, fr, nil, audit)
    assert {:ok, _} = confirm(Habits, habit, hr, nil, audit)
    assert {:ok, label} = RintoPMO.PropertyFixture.label("topic", "mixed records")

    for {context, own, own_rev, other} <- [{Facts, fact, fr, habit}, {Habits, habit, hr, fact}] do
      assert {:ok, [%{revision_id: ^own_rev}]} = context.list()

      assert {:error, :not_found} =
               context.show(%{id: other, view: "full", include_revisions: true})

      assert {:error, :not_found} = context.bind_label(other, {:id, label.id}, audit)
      assert {:ok, ^label} = context.bind_label(own, {:id, label.id}, audit)
      assert {:error, :not_found} = context.unbind_label(other, label.id, audit)
      assert {:ok, [^label]} = context.list_labels(own)

      assert {:ok, [%{revision_id: ^own_rev, labels: [^label]}]} =
               context.list(%{view: "full", label_ids: [label.id]})
    end

    for {id, key, prefix} <- [{fact, "fact_id", "fact"}, {habit, "habit_id", "habit"}] do
      names =
        Repo.all(
          from r in Receipt,
            where: fragment("?->>'resource_id' = ?", r.payload, ^id),
            select: {r.type, r.payload}
        )

      assert Enum.sort(
               Enum.map(names, fn {type, payload} ->
                 assert payload[key] == id
                 {type, payload["change"]}
               end)
             ) == [
               {prefix <> ".revision_decided", "confirmed"},
               {prefix <> ".revision_proposed", "created"},
               {prefix <> ".updated", "label_bound"}
             ]
    end

    for context <- [Facts, Habits] do
      assert {:error, :validation_error, %{fields: _}} = context.list(%{type: :habit})

      assert {:error, :validation_error, %{fields: _}} =
               LegacyKnowledgeFixture.register(context, %{type: :fact}, audit)
    end
  end

  test "semantic readiness, recall and final projection are scoped before ranking", %{
    audit: audit
  } do
    {fact, fr} = register(Facts, audit)
    {habit, hr} = register(Habits, audit)
    assert {:ok, _} = confirm(Facts, fact, fr, nil, audit)
    assert {:ok, _} = confirm(Habits, habit, hr, nil, audit)

    vector = [1.0 | List.duplicate(0.0, 1023)]
    embed(fr, vector)
    assert {:error, :habit_index_updating} = Habits.search(%{q: "mixed"})
    expect(AIMock, :embed_query, fn "mixed" -> {:ok, vector} end)

    expect(AIMock, :rerank, fn "mixed", ["An objective fact"] ->
      {:ok, [%{index: 0, score: 1.0}]}
    end)

    assert {:ok, [%{fact_id: ^fact, revision_id: ^fr}]} = Facts.list(%{q: "mixed"})

    embed(hr, vector)
    expect(AIMock, :embed_query, fn "mixed" -> {:ok, vector} end)

    expect(AIMock, :rerank, fn "mixed", ["A personal preference\n\nFor test design"] ->
      {:ok, [%{index: 0, score: 1.0}]}
    end)

    assert {:ok, [%{habit_id: ^habit, revision_id: ^hr}]} = Habits.search(%{q: "mixed"})
  end

  test "a pending or rejected preference never displaces the confirmed body or moves Skill provenance",
       %{audit: audit} do
    {id, r1} = register(Habits, audit)
    assert {:ok, _} = confirm(Habits, id, r1, nil, audit)

    assert {:ok, %{"skill_id" => skill}} =
             Skills.submit(
               %{
                 name: "Skill",
                 body: "Check boundaries",
                 request_id: "skill",
                 sources: [%{habit_id: id, content_seq: 1, fully_covered: true}]
               },
               audit
             )

    assert {:ok, _} = Skills.confirm(%{id: skill, expected_content_seq: 1}, audit)

    r2 = propose(id, r1, "beta", "New preference", audit)

    assert {:ok,
            %{
              revision_id: ^r1,
              content_source: :dedicated,
              summary: "A personal preference\nFor test design"
            }} =
             Habits.show(%{id: id})

    assert {:ok, %{status: "rejected", current_revision_id: ^r1}} =
             Habits.reject(%{id: id, revision_id: r2}, audit)

    assert {:ok, [%{revision_id: ^r1}]} = Habits.list()
    assert {:ok, [%{revision_id: ^r2}]} = Habits.list_candidates(%{status: "rejected"})
    assert {:ok, []} = Facts.list_candidates(%{status: "rejected"})

    assert {:ok,
            %{approved: true, sources: [%{habit_id: ^id, content_seq: 1, review_needed: false}]}} =
             Skills.show(skill, false)

    refute Repo.exists?(from r in Receipt, where: r.type == "skill.source_review_needed")

    r3 = propose(id, r1, "gamma", "Confirmed replacement", audit)
    assert {:ok, %{current_revision_id: ^r3}} = confirm(Habits, id, r3, r1, audit)

    assert {:ok,
            %{
              revision_id: ^r3,
              content_seq: 3,
              content_source: :dedicated,
              summary: "Confirmed replacement",
              revisions: [
                %{revision_id: ^r3, content_seq: 3, classification: "current_confirmed"},
                %{revision_id: ^r2, content_seq: 2, classification: "rejected"},
                %{revision_id: ^r1, content_seq: 1, classification: "historical_confirmed"}
              ]
            }} =
             Habits.show(%{id: id, include_revisions: true})

    assert {:ok,
            %{
              approved: true,
              sources: [
                %{habit_id: ^id, content_seq: 1, latest_content_seq: 3, review_needed: true}
              ]
            }} = Skills.show(skill, false)

    assert [%{payload: %{"resource_id" => ^skill, "habit_id" => ^id, "habit_content_seq" => 3}}] =
             Repo.all(from r in Receipt, where: r.type == "skill.source_review_needed")

    assert {:ok, %{status: "already_confirmed"}} = confirm(Habits, id, r3, r1, audit)

    assert Repo.aggregate(
             from(r in Receipt, where: r.type == "skill.source_review_needed"),
             :count
           ) == 1
  end

  test "a Habit that was never approved is absent from effective reads but has a rejected revision",
       %{audit: audit} do
    {id, revision} = register(Habits, audit)
    assert {:ok, _} = Habits.reject(%{id: id, revision_id: revision}, audit)
    assert {:ok, []} = Habits.list()
    assert {:error, :not_found} = Habits.show(%{id: id})
    assert {:error, :not_found} = Habits.show(%{id: id, include_revisions: false})

    assert {:ok,
            %{
              habit_id: ^id,
              current_revision_id: nil,
              revisions: [
                %{
                  revision_id: ^revision,
                  status: "rejected",
                  content_source: :dedicated,
                  summary: "A personal preference\nFor test design"
                }
              ]
            } = result} = Habits.show(%{id: id, include_revisions: true})

    refute Map.has_key?(result, :summary)
  end

  test "explicit history does not present an archived approved revision as effective", %{
    audit: audit
  } do
    {id, revision} = register(Facts, audit)
    assert {:ok, _} = confirm(Facts, id, revision, nil, audit)
    assert {:ok, _} = Facts.archive(%{ids: [id]}, audit)
    assert {:ok, []} = Facts.list()
    assert {:error, :not_found} = Facts.show(%{id: id})

    assert {:ok,
            %{
              archived_at: %DateTime{},
              current_revision_id: ^revision,
              revisions: [
                %{revision_id: ^revision, status: "confirmed"}
              ]
            } = result} = Facts.show(%{id: id, include_revisions: true})

    refute Map.has_key?(result, :revision_id)
    refute Map.has_key?(result, :statement)
  end

  defp register(Facts, audit) do
    assert {:ok, %{"fact_id" => id, "pending_revision_id" => revision}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{subject: "Record", statement: "An objective fact", request_id: "same-key"},
               audit
             )

    {id, revision}
  end

  defp register(Habits, audit) do
    assert {:ok, %{"habit_id" => id, "pending_revision_id" => revision}} =
             LegacyKnowledgeFixture.register(
               Habits,
               %{
                 statement: "A personal preference",
                 applies_to: "For test design",
                 request_id: "same-key"
               },
               audit
             )

    {id, revision}
  end

  defp confirm(context, id, revision, base, audit),
    do:
      context.confirm(%{id: id, revision_id: revision, expected_current_revision_id: base}, audit)

  defp propose(id, base, key, text, audit) do
    assert {:ok, %{"revision_id" => revision}} =
             LegacyKnowledgeFixture.propose(
               Habits,
               %{
                 id: id,
                 base_revision_id: base,
                 request_id: key,
                 statement: text,
                 applies_to: if(key == "gamma", do: nil, else: "For test design")
               },
               audit
             )

    revision
  end

  defp embed(revision, vector) do
    rev = Repo.get!(FactRevision, revision)
    profile = ChunkIndex.profile()

    Repo.update_all(
      from(s in ChunkIndexState,
        where: s.revision_id == ^rev.document_revision_id and s.index_profile == ^profile
      ),
      set: [state: :ready]
    )

    Repo.update_all(
      from(c in Chunk,
        where: c.revision_id == ^rev.document_revision_id and c.index_profile == ^profile
      ),
      set: [embedding: Pgvector.new(vector)]
    )
  end
end
