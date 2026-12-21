defmodule RintoPMO.Documents.NativeSelectionPendingTest do
  use RintoPMO.DataCase, async: true

  alias RintoPMO.{Documents, PendingResolutionFixture, Repo}
  alias RintoPMO.Documents.{NativeDocuments, NativeProposals, PendingResolutions, WorkingCopy}

  setup do
    owner = insert(:human_profile)
    author = insert(:multica_agent)
    other = insert(:multica_agent)

    {:ok, doc} =
      NativeDocuments.create(owner, %{
        "scope" => "native",
        "title" => "Order",
        "markdown" => "# A\n\n# B\n\n# C\n\n# D\n"
      })

    {:ok, doc} = PendingResolutionFixture.lock(doc, owner, true)
    origin = doc.latest_revision.id
    [a, b, c, d] = body_ids(doc.latest_revision)

    assert {:ok, %{working_copy: source}} =
             PendingResolutionFixture.save(doc, author, %{
               "block_ops" => [move(c, d), move(b, c)]
             })

    assert body_ids(source) == [a, d, c, b]

    assert {:ok, %{working_copy: other_copy}} =
             PendingResolutionFixture.save(doc, other, %{"block_ops" => [move(c, nil)]})

    assert body_ids(other_copy) == [c, a, b, d]
    assert {:ok, %{proposals: proposals}} = NativeProposals.review(doc.id, owner)
    [selected] = Enum.filter(proposals, &(&1["actor_id"] == other.id))
    {head, receipt} = PendingResolutionFixture.publish_one(doc, owner, selected["id"])
    assert body_ids(head) == [c, a, b, d]
    doc = %{doc | latest_revision: head}

    assert [%{pending: [predecessor, dependent], proposal_count: 0, pending_count: 2}] =
             receipt.remaining

    for {item, block, anchor} <- [{predecessor, c, d}, {dependent, b, c}] do
      assert item["block_id"] == block and item["after_block_id"] == anchor
      assert item["actor_id"] == author.id and item["base_revision_id"] == origin
      assert item["source_copy_id"] == source.id and item["source_copy_version"] == source.version
      assert item["operation"] == "move" and item["reason"] == "conflicting_publication"
    end

    assert {:ok, %{proposals: [], meta: %{pending_count: 2}}} =
             NativeProposals.review(doc.id, owner)

    refute Repo.get(WorkingCopy, source.id)

    {:ok,
     doc: doc, owner: owner, author: author, items: [predecessor, dependent], ids: [a, b, c, d]}
  end

  test "own save retains both original conflicts; placing C after D then B after C restores ADCB",
       ctx do
    %{doc: doc, items: [predecessor, dependent], ids: [a, b, c, d]} = ctx
    assert %{pending: [^predecessor, ^dependent]} = before = own_copy(ctx, doc)
    assert body_ids(before) == [c, a, b, d]

    # An unrelated own edit, then save it back to the published title: neither
    # save consumes a pending ID or recasts B as a selectable move of A.
    assert after_edit = save_title(ctx, before, "Own unrelated edit")
    assert after_edit.version == before.version + 1
    assert after_edit.pending == before.pending
    assert own_copy(ctx, doc) == after_edit
    assert %{pending: [^predecessor, ^dependent]} = saved = save_title(ctx, after_edit, "Order")
    assert own_copy(ctx, doc) == saved

    assert {:error, :unpublished_changes, %{proposal_count: 0, pending_count: 2}} =
             PendingResolutionFixture.lock(doc, ctx.owner, false)

    {doc, receipt} = resolve(ctx, doc, predecessor, position(d))
    assert body_ids(doc.latest_revision) == [a, b, d, c]
    assert receipt.resolution.result["block_id"] == c
    assert %{pending_count: 1, proposal_count: 0} = receipt.remaining
    assert %{pending: [^dependent]} = own_copy(ctx, doc)

    assert {:ok, %{proposals: []}} = NativeProposals.review(doc.id, ctx.owner)

    {doc, receipt} = resolve(ctx, doc, dependent, position(c))
    assert body_ids(doc.latest_revision) == [a, d, c, b]
    assert receipt.resolution.result["block_id"] == b
    assert receipt.locked and receipt.remaining.blockers == []
    assert {:ok, %{locked: false}} = PendingResolutionFixture.lock(doc, ctx.owner, false)
  end

  test "discarding C leaves the original B conflict and does not put A or B into selection",
       ctx do
    %{doc: doc, items: [predecessor, dependent], ids: [a, b, c, d]} = ctx
    head = doc.latest_revision.id
    {doc, receipt} = resolve(ctx, doc, predecessor, nil)
    assert %{previous_revision_id: ^head, current_revision_id: ^head, locked: true} = receipt
    assert receipt.resolution.outcome == :discarded
    assert %{pending: [^dependent]} = copy = own_copy(ctx, doc)
    assert body_ids(copy) == [c, a, b, d]
    assert {:ok, %{proposals: []}} = NativeProposals.review(doc.id, ctx.owner)
    id = dependent["id"]

    assert {:error, :unpublished_changes, %{blockers: [%{pending_ids: [^id]}]}} =
             PendingResolutionFixture.lock(doc, ctx.owner, false)

    {doc, receipt} = resolve(ctx, doc, dependent, nil)
    assert %{previous_revision_id: ^head, current_revision_id: ^head, locked: true} = receipt
    assert receipt.remaining.blockers == []
    assert %{id: nil, pending: []} = own_copy(ctx, doc)
    assert body_ids(doc.latest_revision) == [c, a, b, d]

    assert {:ok, %{data: [%{source: source, outcome: :discarded}]}} =
             PendingResolutions.list(ctx.owner, doc.id, %{"pending_id" => id})

    assert source == Map.drop(dependent, ["id"])
  end

  defp own_copy(ctx, doc) do
    assert {:ok, %{working_copies: [copy]}} =
             Documents.read_content(doc, ctx.author, %{"working_copy" => true, "actor_id" => "me"})

    copy
  end

  defp save_title(ctx, copy, title) do
    assert {:ok, %{working_copy: saved}} =
             PendingResolutionFixture.save(ctx.doc, ctx.author, %{
               "working_copy_id" => copy.id,
               "working_copy_version" => copy.version,
               "title" => title
             })

    saved
  end

  defp resolve(ctx, doc, item, operation) do
    copy = own_copy(ctx, doc)
    blocker = %{working_copy_id: copy.id, working_copy_version: copy.version}
    carrier = Map.merge(ctx, %{doc: doc, blocker: blocker})
    decision = if operation, do: "merge_publish", else: "discard"
    input = PendingResolutionFixture.command(carrier, decision, operation)
    assert {:ok, preview} = PendingResolutions.preview(ctx.owner, doc.id, item["id"], input)
    assert preview.source == Map.drop(item, ["id"])

    assert {:ok, receipt} =
             PendingResolutions.confirm(
               ctx.owner,
               doc.id,
               item["id"],
               PendingResolutionFixture.confirm(input, preview)
             )

    {%{doc | latest_revision: PendingResolutionFixture.read_head(receipt.current_revision_id)},
     receipt}
  end

  defp body_ids(%{blocks: [_title | body]}), do: Enum.map(body, & &1.block_id)
  defp position(anchor), do: %{"operation" => "move_block", "after_block_id" => anchor}
  defp move(id, anchor), do: %{"op" => "move_after", "block_id" => id, "after_block_id" => anchor}
end
