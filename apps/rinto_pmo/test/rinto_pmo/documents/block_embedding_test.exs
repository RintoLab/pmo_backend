defmodule RintoPMO.Documents.BlockEmbeddingTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.Documents
  alias RintoPMO.Documents.{ChunkIndexState, DocumentBlock, DocumentRevision}

  defp vector, do: Pgvector.new(List.duplicate(0.1, 1024))

  defp latest_blocks(document) do
    revision =
      DocumentRevision
      |> where([r], r.document_id == ^document.id)
      |> order_by([r], desc: r.id)
      |> limit(1)
      |> Repo.one!()

    {revision, DocumentBlock |> where([b], b.revision_id == ^revision.id) |> Repo.all()}
  end

  defp document_with(markdown) do
    req = insert(:requirement)

    {:ok, document} =
      Documents.create_document(%{
        title: "上线流程",
        actor_id: insert(:actor).id,
        requirement_id: req.id,
        kind: :general,
        markdown: markdown
      })

    document
  end

  defp commit(document, actor, ops) do
    {:ok, revision} =
      Documents.create_revision(document, %{
        actor_id: actor.id,
        base_revision_id: document.latest_revision.id,
        block_ops: ops
      })

    revision
  end

  test "blocks_v2 revisions stage chunk index state instead of carrying legacy block embeddings" do
    actor = insert(:actor)
    document = document_with("## 改的那块\n\n原内容\n\n## 没改的那块\n\n别动我")
    {_rev1, before} = latest_blocks(document)
    edited = Enum.find(before, &(&1.role == :body and &1.content =~ "改的那块"))

    rev2 =
      commit(document, actor, [
        %{op: "update", block_id: edited.block_id, actor_id: actor.id, content: "## 改的那块\n\n改过的"}
      ])

    {_rev2, after_commit} = latest_blocks(document)
    assert Enum.all?(after_commit, &is_nil(&1.embedding))
    assert Repo.exists?(from s in ChunkIndexState, where: s.revision_id == ^rev2.id)
  end

  test "a block added by a revision starts with no vector" do
    actor = insert(:actor)
    document = document_with("## 一\n\n甲")
    {_revision, blocks} = latest_blocks(document)
    first = Enum.find(blocks, &(&1.role == :body))

    commit(document, actor, [
      %{
        op: "insert_after",
        after_block_id: first.block_id,
        actor_id: actor.id,
        content: "## 二\n\n乙"
      }
    ])

    {_revision, updated_blocks} = latest_blocks(document)
    added = Enum.find(updated_blocks, &(&1.content =~ "二"))
    assert is_nil(added.embedding)
  end

  test "superseded and current blocks_v2 revisions hold no legacy block embeddings" do
    actor = insert(:actor)
    document = document_with("## 一\n\n甲")
    {previous, _blocks} = latest_blocks(document)
    commit(document, actor, [])

    superseded =
      DocumentBlock
      |> where([b], b.revision_id == ^previous.id)
      |> Repo.all()

    assert superseded != []
    assert Enum.all?(superseded, &is_nil(&1.embedding))
  end

  test "a document's first revision has title + body blocks and no legacy vectors" do
    document = document_with("## 一\n\n甲\n\n## 二\n\n乙")
    {revision, blocks} = latest_blocks(document)

    assert length(Enum.filter(blocks, &(&1.role == :body))) == 2
    assert Enum.all?(blocks, &is_nil(&1.embedding))
    assert Repo.exists?(from s in ChunkIndexState, where: s.revision_id == ^revision.id)
  end

  test "a caller cannot set a legacy embedding through changeset" do
    document = document_with("## 一\n\n甲")
    {_revision, blocks} = latest_blocks(document)
    block = Enum.find(blocks, &(&1.role == :body))

    changeset = DocumentBlock.changeset(block, %{content: "改了", embedding: vector()})
    refute Map.has_key?(changeset.changes, :embedding)
  end
end
