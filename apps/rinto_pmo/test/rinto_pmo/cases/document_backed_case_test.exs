defmodule RintoPMO.Cases.DocumentBackedCaseTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.{Actors, LegacyKnowledgeFixture, Requirements}
  alias RintoPMO.Cases.{Access, Case, Content, Deletion, Reads, Writes}
  alias RintoPMO.Documents.{Document, DocumentBlock, DocumentRevision, RevisionEvent}
  alias RintoPMO.Knowledge.{Fact, FactRevision, Facts, Habits, Manuscripts}
  alias RintoPMO.MCPCredentials.Credential

  setup do
    actor = Actors.get_owner() || insert(:human_profile)
    agent = insert(:multica_agent)
    %{access: Access.web(actor), actor: actor, agent: agent}
  end

  defp attrs(markdown \\ "## Same\nText🙂\n## Same\nText🙂\n") do
    %{"request_id" => UUIDv7.generate(), "title" => "Decision", "markdown" => markdown}
  end

  defp register_dedicated(human, agent, type, title, markdown) do
    keys = ["tool:#{type}-register", "tool:#{type}-propose_correction", "tool:#{type}-show"]
    token = "pmo_mcp_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    credential =
      Repo.insert!(%Credential{
        actor_id: agent.id,
        issued_by_id: human.id,
        digest: :crypto.hash(:sha256, token),
        capability_keys: Enum.sort(keys)
      })

    caller = {:mcp, agent.id, credential.id, MapSet.new(keys)}

    assert {:ok, %{"id" => id, "revision_id" => rid}} =
             Manuscripts.register(caller, type, %{
               "title" => title,
               "markdown" => markdown,
               "request_id" => UUIDv7.generate()
             })

    {id, rid, caller}
  end

  test "creates dedicated content once, preserves blocks, and appends without indexing", %{
    access: access
  } do
    payload = attrs()

    assert {:ok, %{"id" => id, "revision_id" => first, "replayed" => false}} =
             Content.register(access, payload)

    assert {:ok, %{"id" => ^id, "replayed" => true}} = Content.register(access, payload)

    assert {:error, :request_id_conflict} =
             Content.register(access, %{payload | "title" => "Different"})

    document = Repo.get!(Case, id).document_id
    assert %Document{is_native: false, content_format: :blocks_v2} = Repo.get!(Document, document)

    assert {:ok, %{revision_id: ^first, blocks: [one, two]}} = Reads.show(access, id, "content")
    assert one.content == two.content

    change = %{
      "base_revision_id" => first,
      "block_ops" => [
        %{"op" => "update", "block_id" => two.block_id, "content" => "Corrected🙂\n"}
      ]
    }

    assert {:ok, %{revision_id: second, changed: true}} = Content.update(access, id, change)

    assert {:ok, %{blocks: [^one, %{block_id: two_id, content: "Corrected🙂\n"}]}} =
             Reads.show(access, id, "content")

    assert two_id == two.block_id
    assert {:error, :case_revision_conflict} = Content.update(access, id, change)

    assert {:ok, %{changed: false, revision_id: ^second}} =
             Content.update(access, id, %{change | "base_revision_id" => second})

    assert {:ok, %{blocks: [^one, ^two]}} = Reads.revision(id, first)

    assert Repo.aggregate(from(e in RevisionEvent, where: e.document_id == ^document), :count) ==
             2

    refute Repo.exists?(
             from i in "document_chunk_indexes",
               where: i.revision_id in ^[Ecto.UUID.dump!(first), Ecto.UUID.dump!(second)]
           )

    refute Repo.exists?(
             from j in Oban.Job, where: j.worker == "RintoPMO.Documents.ChunkIndexWorker"
           )

    assert {:error, :not_found} = Reads.revision(id, UUIDv7.generate())
  end

  test "validates each field and leaves no partial edit", %{access: access} do
    assert {:error, :validation_error, %{title: _}} =
             Content.register(access, %{attrs() | "title" => " "})

    assert {:error, :validation_error, %{markdown: _}} = Content.register(access, attrs("\n"))

    assert {:ok, %{"id" => id, "revision_id" => first}} =
             Content.register(access, attrs("One block"))

    assert {:ok, %{blocks: [block]}} = Reads.show(access, id, "content")

    assert {:error, :validation_error, _} =
             Content.update(access, id, %{"base_revision_id" => first, "block_ops" => []})

    assert {:error, :validation_error, _} =
             Content.update(access, id, %{
               "base_revision_id" => first,
               "block_ops" => [%{"op" => "delete", "block_id" => block.block_id}]
             })

    assert {:ok, %{revision_id: ^first}} = Reads.show(access, id)
  end

  test "deletes only the owned three-version closure and rejects stale impact", %{access: access} do
    assert {:ok, %{"id" => id, "revision_id" => first}} = Content.register(access, attrs())

    assert {:ok, %{revision_id: second}} =
             Content.update(access, id, %{"base_revision_id" => first, "title" => "Updated"})

    assert {:ok, %{revision_id: third}} =
             Content.update(access, id, %{"base_revision_id" => second, "title" => "Final"})

    did = Repo.get!(Case, id).document_id

    assert {:ok, %{revision_count: 3, revision_id: ^third, impact_version: stale}} =
             Deletion.impact(access, id, %{})

    request = UUIDv7.generate()
    assert {:ok, %{"changed" => true}} = Writes.mark(access, id, true, request)
    assert {:ok, %{"changed" => true}} = Writes.mark(access, id, false, UUIDv7.generate())
    assert {:ok, %{"replayed" => true}} = Writes.mark(access, id, true, request)
    assert {:error, :case_impact_changed} = Deletion.delete(access, id, stale)

    assert {:ok, %{impact_version: fresh, pending_delete: false}} =
             Deletion.impact(access, id, %{})

    Repo.query!("""
    CREATE FUNCTION pg_temp.fail_case_document_delete() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'case rollback fixture';
    END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER fail_case_document_delete BEFORE DELETE ON documents
    FOR EACH ROW EXECUTE FUNCTION pg_temp.fail_case_document_delete()
    """)

    assert_raise Postgrex.Error, ~r/case rollback fixture/, fn ->
      Deletion.delete(access, id, fresh)
    end

    assert Repo.aggregate(from(e in RevisionEvent, where: e.document_id == ^did), :count) == 3
    assert {:ok, %{impact_version: ^fresh, revision_count: 3}} = Deletion.impact(access, id, %{})
    Repo.query!("DROP TRIGGER fail_case_document_delete ON documents")
    assert {:ok, :deleted} = Deletion.delete(access, id, fresh)
    refute Repo.get(Document, did)
    refute Repo.exists?(from r in DocumentRevision, where: r.document_id == ^did)
    refute Repo.exists?(from e in RevisionEvent, where: e.document_id == ^did)
    assert {:error, :not_found} = Reads.show(access, id)
  end

  test "option A: D qualifies pending-only link and reverse lookup while list/confirm without D do not",
       %{access: access, actor: human, agent: agent} do
    assert {:ok, %{"id" => id}} = Content.register(access, attrs())

    {fact_id, revision_id, _} =
      register_dedicated(human, agent, :fact, "Pending", "Candidate body")

    no_detail =
      Access.mcp(
        agent,
        ~w(tool:case-show tool:case-link_fact tool:case-unlink_fact tool:fact-list tool:fact-confirm tool:fact-reject)
      )

    assert {:error, :forbidden} = Writes.set_knowledge(no_detail, id, :fact, fact_id, true)

    show_only =
      Access.mcp(
        agent,
        ~w(tool:case-show tool:fact-show tool:case-link_fact tool:case-unlink_fact)
      )

    template_only =
      Access.mcp(
        agent,
        ~w(resource_template:rinto://case/{id} resource_template:rinto://fact/{id} tool:case-link_fact tool:case-unlink_fact)
      )

    assert {:ok, %{changed: true}} = Writes.set_knowledge(show_only, id, :fact, fact_id, true)
    assert {:ok, detail_no_d} = Reads.show(no_detail, id)
    refute Map.has_key?(detail_no_d, :facts)

    for granted <- [show_only, template_only, access] do
      assert {:ok,
              %{
                facts: [
                  %{
                    id: ^fact_id,
                    type: :fact,
                    revision_id: ^revision_id,
                    status: :pending,
                    content_source: :dedicated,
                    title: "Pending",
                    markdown: "Candidate body"
                  } = peer
                ]
              }} = Reads.show(granted, id)

      refute Map.has_key?(peer, :document_id)
      refute Map.has_key?(peer, :subject)
    end

    assert {:ok, %{changed: true}} =
             Writes.set_knowledge(template_only, id, :fact, fact_id, false)

    assert {:ok, %{facts: []}} = Reads.show(show_only, id)
  end

  test "Path D resolves exact confirmed dedicated revision (never physical latest) alongside legacy rows",
       %{access: access, actor: human, agent: agent} do
    assert {:ok, %{"id" => id}} = Content.register(access, attrs())
    audit = %{actor_id: human.id, channel: "web"}

    {ded_fact_id, rev_a, caller} =
      register_dedicated(human, agent, :fact, "Confirmed A", "Body A")

    assert {:ok, _} =
             Facts.confirm(
               %{id: ded_fact_id, revision_id: rev_a, expected_current_revision_id: nil},
               audit
             )

    # Propose newer pending revision B which becomes is_latest=true on the physical Document.
    assert {:ok, %{"revision_id" => rev_b}} =
             Manuscripts.propose(caller, :fact, ded_fact_id, %{
               "base_revision_id" => rev_a,
               "expected_pending_revision_id" => nil,
               "title" => "Pending B",
               "markdown" => "Body B should not replace A",
               "request_id" => UUIDv7.generate()
             })

    refute rev_a == rev_b

    # Dedicated Habit with empty title "" must preserve empty title verbatim.
    {ded_habit_id, habit_rev, _} = register_dedicated(human, agent, :habit, "", "Untitled habit")

    assert {:ok, _} =
             Habits.confirm(
               %{id: ded_habit_id, revision_id: habit_rev, expected_current_revision_id: nil},
               audit
             )

    # Positive legacy Fact coexisting in the same Case.
    assert {:ok, %{"fact_id" => legacy_id, "pending_revision_id" => legacy_rev}} =
             LegacyKnowledgeFixture.register(
               Facts,
               %{
                 subject: "Legacy Fact",
                 statement: "Legacy statement",
                 applies_to: "Legacy scope",
                 evidence: "Legacy evidence",
                 request_id: UUIDv7.generate()
               },
               %{actor_id: agent.id, channel: "mcp"}
             )

    assert {:ok, _} =
             Facts.confirm(
               %{id: legacy_id, revision_id: legacy_rev, expected_current_revision_id: nil},
               audit
             )

    assert {:ok, %{changed: true}} = Writes.set_knowledge(access, id, :fact, ded_fact_id, true)
    assert {:ok, %{changed: true}} = Writes.set_knowledge(access, id, :fact, legacy_id, true)
    assert {:ok, %{changed: true}} = Writes.set_knowledge(access, id, :habit, ded_habit_id, true)

    assert {:ok, %{facts: facts, habits: [habit]}} = Reads.show(access, id)
    by_id = Map.new(facts, &{&1.id, &1})

    assert %{
             id: ^ded_fact_id,
             type: :fact,
             revision_id: ^rev_a,
             status: :confirmed,
             content_source: :dedicated,
             title: "Confirmed A",
             markdown: "Body A"
           } = ded_peer = by_id[ded_fact_id]

    refute Map.has_key?(ded_peer, :document_id)
    refute Map.has_key?(ded_peer, :content_document_id)
    refute Map.has_key?(ded_peer, :document_revision_id)

    assert %{
             id: ^legacy_id,
             type: :fact,
             revision_id: ^legacy_rev,
             status: :confirmed,
             content_source: :dedicated,
             title: "Legacy Fact",
             markdown: "Legacy statement\n\nLegacy scope\n\nLegacy evidence"
           } = legacy_peer = by_id[legacy_id]

    refute Map.has_key?(legacy_peer, :document_id)
    refute Map.has_key?(legacy_peer, :content_document_id)
    refute Map.has_key?(legacy_peer, :document_revision_id)

    assert %{
             id: ^ded_habit_id,
             type: :habit,
             revision_id: ^habit_rev,
             status: :confirmed,
             content_source: :dedicated,
             title: "",
             markdown: "Untitled habit",
             content_seq: 1
           } = habit

    # Verify dedicated_documents/0 excludes Requirement and Knowledge dedicated documents.
    {:ok, {req, _}} =
      Requirements.create_requirement(
        {:web, human.id, Actors.actor_token_generation()},
        %{"title" => "Req", "description" => "Body", "priority" => 2}
      )

    fact_doc_id = Repo.get!(Fact, ded_fact_id).document_id
    habit_doc_id = Repo.get!(Fact, ded_habit_id).document_id
    case_doc_id = Repo.get!(Case, id).document_id

    visible_docs =
      Content.dedicated_documents() |> select([d], d.id) |> Repo.all() |> MapSet.new()

    assert MapSet.member?(visible_docs, case_doc_id)
    refute MapSet.member?(visible_docs, req.document_id)
    refute MapSet.member?(visible_docs, fact_doc_id)
    refute MapSet.member?(visible_docs, habit_doc_id)
  end

  test "permanent delete refuses shared requirement or knowledge dedicated documents and corrupted targets fail closed",
       %{access: access, actor: human, agent: agent} do
    {:ok, {req, _}} =
      Requirements.create_requirement(
        {:web, human.id, Actors.actor_token_generation()},
        %{"title" => "Req guard", "description" => "Body", "priority" => 2}
      )

    {fact_id, fact_rev, _} = register_dedicated(human, agent, :fact, "Guard Fact", "Body")

    assert {:ok, _} =
             Facts.confirm(
               %{id: fact_id, revision_id: fact_rev, expected_current_revision_id: nil},
               %{actor_id: human.id, channel: "web"}
             )

    fact = Repo.get!(Fact, fact_id)

    for shared_doc_id <- [req.document_id, fact.document_id] do
      rogue =
        Repo.insert!(%Case{
          document_id: shared_doc_id,
          pending_delete: false
        })

      assert {:error, :case_content_unavailable} = Deletion.impact(access, rogue.id, %{})

      assert {:error, :case_content_unavailable} =
               Deletion.delete(access, rogue.id, Base.url_encode64(<<0::256>>, padding: false))

      assert Repo.get(Case, rogue.id)
      assert Repo.get(Document, shared_doc_id)
    end

    # Corrupted dedicated target blocks (missing title block) fail closed (503 / :case_content_unavailable)
    # on both Case read and deletion impact without falling back to legacy or is_latest.
    assert {:ok, %{"id" => case_id}} = Content.register(access, attrs("Case body"))
    assert {:ok, %{changed: true}} = Writes.set_knowledge(access, case_id, :fact, fact_id, true)
    doc_rev_id = Repo.get!(FactRevision, fact_rev).document_revision_id

    Repo.delete_all(
      from b in DocumentBlock,
        where: b.revision_id == ^doc_rev_id and b.position == 0
    )

    assert {:error, :case_content_unavailable} = Reads.show(access, case_id)
    assert {:error, :case_content_unavailable} = Deletion.impact(access, case_id, %{})
  end
end
