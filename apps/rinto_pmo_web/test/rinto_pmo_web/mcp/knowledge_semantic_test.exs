defmodule RintoPMOWeb.MCP.KnowledgeSemanticTest do
  use RintoPMOWeb.MCPHelpers, async: false

  import Ecto.Query
  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.AIMock
  alias RintoPMO.Documents.{Chunk, ChunkIndex, ChunkIndexState}

  alias RintoPMO.Knowledge.{
    Fact,
    FactIndex,
    FactLabel,
    FactRevision,
    HabitLabel,
    HabitManagement,
    Habits
  }

  alias RintoPMO.LegacyKnowledgeFixture

  alias RintoPMO.Repo
  alias RintoPMOWeb.MCP.FixtureServer, as: All

  for {kind, index} <- [fact: FactIndex, habit: HabitManagement] do
    @kind kind
    @index index
    test "#{kind} assembly and effective reads keep all qualified results, not just the first rerank batch" do
      {:ok, %{id: label}} = RintoPMO.PropertyFixture.label("topic", "target")
      for index <- 1..51, do: stored(@kind, "good #{index}", label, vector())
      edge = stored(@kind, "threshold-match", label, vector())
      stored(@kind, "weak score", label, vector())
      stored(@kind, "cosine-excluded", label, vector(0.0, 1.0))
      stored(@kind, "unbound outside label", nil, nil)

      assert {:ok, %{count: 54}} = @index.temporary_skill(label, nil)
      assert {:ok, plain} = @index.list_effective(label, nil)

      assert Enum.map(plain, &record_text/1) ==
               Enum.map(1..51, &"good #{&1}") ++
                 ["threshold-match", "weak score", "cosine-excluded"]

      expect_rank(2)

      assert {:ok, %{markdown: markdown, count: 52, byte_length: length}} =
               @index.temporary_skill(label, "check")

      assert byte_size(markdown) == length
      assert markdown =~ "threshold-match"
      assert markdown =~ "good 51"
      refute markdown =~ "weak score"
      refute markdown =~ "cosine-excluded"
      refute markdown =~ "unbound outside label"

      expect_rank(2)
      assert {:ok, ranked} = @index.list_effective(label, "check")
      assert length(ranked) == 52
      assert List.last(ranked).id == edge.id
      assert ranked == Enum.sort_by(Enum.take(plain, 51), & &1.id) ++ [Enum.at(plain, 51)]

      for read <- [&@index.temporary_skill/2, &@index.list_effective/2] do
        expect(AIMock, :embed_query, fn "check" -> {:ok, vector()} end)
        expect(AIMock, :rerank, fn "check", batch -> scores(batch) end)
        expect(AIMock, :rerank, fn "check", _batch -> {:error, {:http, 503, "fixture"}} end)
        assert {:error, :ai_unavailable, %{stage: :rerank}} = read.(label, "check")
      end
    end
  end

  test "a stale or unindexed candidate is reported, not silently dropped", %{current_actor: agent} do
    %{id: id} = stored(:habit, "current", nil, nil)
    assert {:error, :habit_index_updating} = HabitManagement.list_effective(nil, "check")

    phys_id = current_revision(id).document_revision_id
    profile = ChunkIndex.profile()

    Repo.update_all(
      from(c in Chunk, where: c.revision_id == ^phys_id and c.index_profile == ^profile),
      set: [embedding: Pgvector.new(vector())]
    )

    Repo.update_all(
      from(s in ChunkIndexState,
        where: s.revision_id == ^phys_id and s.index_profile == ^profile
      ),
      set: [state: :ready]
    )

    expect(AIMock, :embed_query, fn "check" -> {:ok, vector()} end)

    expect(AIMock, :rerank, fn "check", ["current"] = batch ->
      assert {:ok, [%{archived_at: %DateTime{}}]} =
               Habits.archive(%{ids: [id]}, %{actor_id: agent.id, channel: "mcp"})

      scores(batch)
    end)

    assert {:error, :habit_index_updating} = HabitManagement.list_effective(nil, "check")
  end

  test "a late habit index job cannot attach a former generation's vector", %{
    current_actor: agent
  } do
    %{id: id} = stored(:habit, "H1", nil, nil)
    audit = %{actor_id: agent.id, channel: "mcp"}
    profile = ChunkIndex.profile()
    old_rev = current_revision(id)

    assert :ok =
             ChunkIndex.fill(old_rev.document_revision_id, profile, fn texts ->
               assert texts == ["H1"]

               assert {:ok, %{"revision_id" => revision}} =
                        LegacyKnowledgeFixture.propose(
                          Habits,
                          %{
                            id: id,
                            base_revision_id: old_rev.id,
                            statement: "H2",
                            request_id: "h2"
                          },
                          audit
                        )

               assert {:ok, _} =
                        Habits.confirm(
                          %{
                            id: id,
                            revision_id: revision,
                            expected_current_revision_id: old_rev.id
                          },
                          audit
                        )

               {:ok, [vector()]}
             end)

    new_rev = current_revision(id)
    assert new_rev.habit_content_seq == 2
    assert refusal!(call(All, "habit-list", %{"q" => "check"})) =~ "habit_index_updating"

    assert :ok =
             ChunkIndex.fill(new_rev.document_revision_id, profile, fn ["H2"] ->
               {:ok, [vector()]}
             end)

    expect_rank(1)

    assert {:ok, [%{habit_id: ^id, content_seq: 2, summary: "H2"}]} =
             call(All, "habit-list", %{"q" => "check"})
  end

  defp record_text(%{body: body}), do: body
  defp record_text(%{statement: statement}), do: statement

  defp expect_rank(batches) do
    expect(AIMock, :embed_query, fn "check" -> {:ok, vector()} end)
    expect(AIMock, :rerank, batches, fn "check", batch -> scores(batch) end)
  end

  defp scores(batch) do
    assert length(batch) <= 50
    refute Enum.any?(batch, &String.contains?(&1, "cosine-excluded"))
    refute Enum.any?(batch, &String.contains?(&1, "unbound outside label"))

    {:ok,
     Enum.with_index(batch, fn body, index ->
       score =
         cond do
           String.contains?(body, "weak score") -> 0.49
           String.contains?(body, "threshold-match") -> 0.50
           true -> 0.9
         end

       %{index: index, score: score}
     end)}
  end

  defp current_revision(id), do: Repo.get!(FactRevision, Repo.get!(Fact, id).current_revision_id)

  defp stored(type, text, label, vec),
    do: LegacyKnowledgeFixture.import_snapshot(fn -> seed_snapshot(type, text, label, vec) end)

  defp seed_snapshot(type, text, label, vec) do
    now = DateTime.utc_now()
    actor = insert(:multica_agent)
    title = if type == :habit, do: "", else: "Example"

    doc =
      Repo.insert!(%RintoPMO.Documents.Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    phys =
      Repo.insert!(%RintoPMO.Documents.DocumentRevision{
        document_id: doc.id,
        creator_id: actor.id
      })

    Repo.insert!(%RintoPMO.Documents.DocumentBlock{
      revision_id: phys.id,
      block_id: UUIDv7.generate(),
      position: 0,
      role: :title,
      content: title,
      actor_id: actor.id
    })

    body_block =
      Repo.insert!(%RintoPMO.Documents.DocumentBlock{
        revision_id: phys.id,
        block_id: UUIDv7.generate(),
        position: 1,
        role: :body,
        content: text,
        actor_id: actor.id
      })

    profile = RintoPMO.Documents.ChunkIndex.profile()

    Repo.insert!(%RintoPMO.Documents.ChunkIndexState{
      revision_id: phys.id,
      index_profile: profile,
      state: if(vec, do: :ready, else: :building)
    })

    Repo.insert!(%RintoPMO.Documents.Chunk{
      document_id: doc.id,
      revision_id: phys.id,
      document_block_id: body_block.id,
      start_byte: 0,
      end_byte: byte_size(text),
      index_profile: profile,
      embedding: if(vec, do: Pgvector.new(vec))
    })

    fact =
      Repo.insert!(%Fact{
        type: type,
        content_source: :dedicated,
        document_id: doc.id,
        habit_content_seq: if(type == :habit, do: 1),
        actor_id: actor.id,
        registered_at: now,
        registered_via: %{}
      })

    revision =
      Repo.insert!(%FactRevision{
        fact_id: fact.id,
        content_document_id: doc.id,
        document_revision_id: phys.id,
        habit_content_seq: if(type == :habit, do: 1),
        proposed_at: now,
        proposed_via: %{},
        status: :confirmed,
        reviewed_at: now
      })

    case {type, label} do
      {_, nil} -> :ok
      {:fact, label} -> Repo.insert!(%FactLabel{fact_id: fact.id, label_id: label})
      {:habit, label} -> Repo.insert!(%HabitLabel{habit_id: fact.id, label_id: label})
    end

    fact |> Ecto.Changeset.change(current_revision_id: revision.id) |> Repo.update!()
  end

  defp vector(x \\ 1.0, y \\ 0.0), do: [x, y | List.duplicate(0.0, 1_022)]
end
