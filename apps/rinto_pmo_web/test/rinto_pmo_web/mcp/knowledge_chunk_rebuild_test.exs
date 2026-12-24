defmodule RintoPMOWeb.MCP.KnowledgeChunkRebuildTest do
  use RintoPMOWeb.MCPHelpers,
    async: false,
    parameterize: [%{type: :fact}, %{type: :habit}]

  import Ecto.Query
  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.{AIMock, Repo}

  alias RintoPMO.Documents.{
    Chunk,
    ChunkIndex,
    ChunkIndexState,
    ChunkIndexWorker,
    DocumentBlock,
    DocumentRevision
  }

  alias RintoPMO.Knowledge.{Change, ChunkRebuild, Fact, FactRevision, RevisionWrites}
  alias RintoPMOWeb.MCP.Servers.All

  test "new profile recovers only the approved business version and retries an exhausted embedding without rewriting it",
       c do
    type = c.type
    ai = Application.fetch_env!(:rinto_pmo, :ai)
    on_exit(fn -> Application.put_env(:rinto_pmo, :ai, ai) end)
    old_profile = ChunkIndex.profile()

    assert {:ok, %{"id" => id, "revision_id" => a}} =
             call(All, "#{type}-register", %{
               "title" => "A",
               "markdown" => "Past approved body",
               "request_id" => "a"
             })

    confirm(c, id, a, nil)
    b = propose(type, id, a, "b", "Approved current body")
    confirm(c, id, b, a)
    pending = propose(type, id, b, "c", "Private pending body")

    {past_version, current_version, pending_version} =
      {physical(a), physical(b), physical(pending)}

    assert Repo.get!(DocumentRevision, pending_version).is_latest
    assert :ok = ChunkIndex.fill(current_version, old_profile, &vectors/1)
    old_chunks = chunk_ids(current_version, old_profile)
    before = snapshot(type, id)

    Application.put_env(:rinto_pmo, :ai, Keyword.put(ai, :embedding_model, "fixture-new-profile"))
    profile = ChunkIndex.profile()
    refute profile == old_profile
    assert nil == group(current_version, profile)
    expect(AIMock, :embed_query, 1, fn "approved" -> {:ok, vector()} end)
    assert refusal!(semantic(type)) =~ "#{type}_index_updating"
    assert {:ok, %{count: 0, next: nil}} = ChunkIndex.rebuild_batch()
    assert group(current_version, profile) == nil

    assert {:ok, %{count: 1, next: ^id}} = ChunkRebuild.batch(type, 1)
    assert {:ok, %{count: 0, next: nil}} = ChunkRebuild.batch(type, 1, id)
    assert {:ok, %{count: 1, next: nil}} = ChunkRebuild.batch(type)
    assert nil == group(past_version, profile)
    assert nil == group(pending_version, profile)
    assert %{state: :building} = group(current_version, profile)
    ids = chunk_ids(current_version, profile)
    assert ids != []
    assert [job] = jobs(current_version, profile)

    expect(AIMock, :embed_documents, fn _ -> {:error, {:http, 503, "fixture"}} end)
    assert {:error, {:http, 503, "fixture"}} = ChunkIndexWorker.perform(job)
    assert %{state: :failed} = group(current_version, profile)
    assert refusal!(semantic(type)) =~ "ai_unavailable"
    job |> Ecto.Changeset.change(state: "discarded") |> Repo.update!()

    assert {:ok, %{count: 1}} = ChunkRebuild.batch(type)
    assert {:ok, %{count: 1}} = ChunkRebuild.batch(type)
    assert [retry] = Enum.reject(jobs(current_version, profile), &(&1.state == "discarded"))
    refute retry.id == job.id

    expect(AIMock, :embed_documents, fn texts ->
      assert texts == ["Revision b", "Approved current body"]
      vectors(texts)
    end)

    assert :ok = ChunkIndexWorker.perform(retry)
    assert %{state: :ready} = group(current_version, profile)
    assert %{state: :ready} = group(current_version, old_profile)
    assert chunk_ids(current_version, old_profile) == old_chunks
    assert chunk_ids(current_version, profile) == ids
    assert {:ok, %{count: 1}} = ChunkRebuild.batch(type)
    assert length(jobs(current_version, profile)) == 2
    assert snapshot(type, id) == before

    expect(AIMock, :rerank, fn "approved", ["Approved current body"] ->
      {:ok, [%{index: 0, score: 0.9}]}
    end)

    id_key = if type == :fact, do: :fact_id, else: :habit_id

    assert {:ok, [%{^id_key => ^id, revision_id: ^b, summary: "Approved current body"}]} =
             semantic(type)
  end

  defp confirm(c, id, rid, prior) do
    assert {:ok, _} =
             RevisionWrites.confirm(
               c.type,
               %{id: id, revision_id: rid, expected_current_revision_id: prior},
               %{actor_id: c.human_actor.id, channel: "http_api"}
             )
  end

  defp propose(type, id, base, key, text) do
    assert {:ok, %{"revision_id" => rid}} =
             call(All, "#{type}-propose_correction", %{
               "id" => id,
               "base_revision_id" => base,
               "expected_pending_revision_id" => nil,
               "title" => "Revision #{key}",
               "markdown" => text,
               "request_id" => key
             })

    rid
  end

  defp physical(id), do: Repo.get!(FactRevision, id).document_revision_id

  defp group(version, profile),
    do: Repo.get_by(ChunkIndexState, revision_id: version, index_profile: profile)

  defp chunk_ids(version, profile),
    do:
      Repo.all(
        from(c in Chunk,
          where: c.revision_id == ^version and c.index_profile == ^profile,
          order_by: c.id,
          select: c.id
        )
      )

  defp jobs(version, profile) do
    Repo.all(
      from(j in Oban.Job,
        where:
          j.worker == ^inspect(ChunkIndexWorker) and
            fragment(
              "?->>'revision_id' = ? AND ?->>'index_profile' = ?",
              j.args,
              ^version,
              j.args,
              ^profile
            ),
        order_by: j.id
      )
    )
  end

  defp snapshot(type, id) do
    record = Repo.get!(Fact, id)
    revisions = Repo.all(from(r in FactRevision, where: r.fact_id == ^id, order_by: r.id))
    versions = Enum.map(revisions, & &1.document_revision_id)
    blocks = Repo.all(from(b in DocumentBlock, where: b.revision_id in ^versions, order_by: b.id))
    {record, revisions, blocks, Change.list(type, id)}
  end

  defp semantic(type), do: call(All, "#{type}-list", %{"q" => "approved", "limit" => 1})
  defp vector, do: [1.0 | List.duplicate(0.0, 1_023)]
  defp vectors(texts), do: {:ok, Enum.map(texts, fn _ -> vector() end)}
end
