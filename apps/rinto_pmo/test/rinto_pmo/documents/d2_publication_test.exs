defmodule RintoPMO.Documents.D2PublicationTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.Annotations.Annotation

  alias RintoPMO.Documents.{
    ChangeSnapshot,
    DocumentRevision,
    NativeDocuments,
    NativeProposals,
    Publication,
    RevisionEvent,
    WorkingCopies,
    WorkingCopy
  }

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.PublishWebhooks.Delivery

  setup do
    %{
      owner: insert(:human_profile),
      first: insert(:multica_agent),
      second: insert(:multica_agent)
    }
  end

  test "preview is read-only; title-only publication retains and reidentifies remaining work",
       c do
    d = document(c.owner)
    [_, body] = d.latest_revision.blocks

    assert {:ok, %{working_copy: prior}} =
             save(d, c.first, %{
               "title" => "Selected title",
               "block_ops" => [edit_block(body, "Later deadline")]
             })

    annotation = annotation(d, c.owner)
    [title, _other] = proposals(d, c.owner)
    input = entry(d, [title["id"]], %{"confirm_annotation_ids" => [annotation.id]})

    assert {:ok, preview} = preview(c.owner, [input])
    assert {:ok, ^preview} = preview(c.owner, [input])

    assert [
             %{
               before: %{title: "Original", markdown: "Original deadline"},
               after: %{title: "Selected title", markdown: "Original deadline"}
             }
           ] = preview.previews

    assert Repo.aggregate(ChangeSnapshot, :count) == 0
    assert Repo.aggregate(RevisionEvent, :count) == 1
    assert Repo.get!(WorkingCopy, prior.id).body["title"] == "Selected title"
    refute Repo.get!(Annotation, annotation.id).confirmed_at

    assert {:ok, %{publications: [published]}} = publish(c.owner, [input], preview)
    assert published.creator_id == c.owner.id and published.locked
    assert published.accepted == [title["id"]]

    assert Repo.get!(Annotation, annotation.id).confirmed_by_revision_id ==
             published.current_revision_id

    assert Repo.get!(ChangeSnapshot, title["id"]).source_copy_id == prior.id

    assert Repo.get!(ChangeSnapshot, title["id"]).published_revision_id ==
             published.current_revision_id

    refute Repo.get(WorkingCopy, prior.id)
    assert [remaining] = Repo.all(WorkingCopy)
    assert remaining.base_revision_id == published.current_revision_id and remaining.version == 1

    assert [%{"block_id" => original_id, "content" => "Later deadline"}] =
             remaining.body["blocks"]

    assert original_id == body.block_id
    assert Repo.aggregate(Delivery, :count) == 0

    assert ["document.created", "document.updated"] ==
             Repo.all(from r in Receipt, order_by: r.type, select: r.type)
  end

  test "unselected author saving invalidates the preview without publishing or pinning", c do
    d = document(c.owner)
    [_, body] = d.latest_revision.blocks
    {:ok, _} = save(d, c.first, %{"title" => "Selected"})

    {:ok, %{working_copy: other}} =
      save(d, c.second, %{"block_ops" => [edit_block(body, "Before preview")]})

    input = entry(d, [proposal_id(d, c.owner, "title")])
    assert {:ok, preview} = preview(c.owner, [input])

    assert {:ok, _} =
             save(d, c.second, %{"block_ops" => [edit_block(body, "After preview")]}, other)

    assert {:error, :publication_preview_changed, %{}} = publish(c.owner, [input], preview)
    assert Repo.aggregate(RevisionEvent, :count) == 1
    assert Repo.aggregate(ChangeSnapshot, :count) == 0
    assert Repo.get!(WorkingCopy, other.id).version == 2
  end

  test "a rebase retains a disabled author's lost block edit as pending; no implicit unlock", c do
    d = document(c.owner, "Original", "# X\n\nCurrent deadline")
    [_, x] = d.latest_revision.blocks
    {:ok, _} = save(d, c.first, %{"block_ops" => [%{"op" => "delete", "block_id" => x.block_id}]})
    {:ok, _} = save(d, c.second, %{"block_ops" => [edit_block(x, "Their edit")]})

    disabled =
      c.second |> change(enabled: false, archived_at: DateTime.utc_now()) |> Repo.update!()

    input = entry(d, [proposal_id(d, c.owner, "delete")])
    assert {:ok, preview} = preview(c.owner, [input])
    assert {:ok, %{publications: [result]}} = publish(c.owner, [input], preview)
    head = Repo.get!(DocumentRevision, result.current_revision_id)
    d = %{d | latest_revision: head}

    assert {:ok, %{proposals: [], meta: %{proposal_count: 0, pending_count: 1}}} =
             NativeProposals.review(d.id, c.owner)

    assert {:error, :unpublished_changes, %{pending_count: 1}} = set_lock(d, c.owner, false)
    assert [successor] = Repo.all(WorkingCopy)
    assert successor.actor_id == disabled.id
    assert [pending] = successor.pending
    assert pending["block_id"] == x.block_id and pending["base_revision_id"] == head.parent_id

    assert [
             %{
               working_copy_id: id,
               working_copy_version: 1,
               base_revision_id: current,
               pending: [^pending]
             }
           ] = result.remaining

    assert {id, current} == {successor.id, head.id}
    enabled = disabled |> change(enabled: true, archived_at: nil) |> Repo.update!()

    assert {:ok, %{working_copy: %{id: nil, pending: []}}} =
             save(d, enabled, %{"resolve_pending_ids" => [pending["id"]]}, successor)

    assert {:ok, %{locked: false}} = set_lock(d, c.owner, false)
  end

  test "two inserts and a move require the selected predecessor and preserve their real IDs", c do
    d = document(c.owner, "Original", "# Z\n\n# A\n")
    [_, z, a] = d.latest_revision.blocks

    ops = [
      %{
        "op" => "insert_after",
        "client_ref" => "x",
        "after_block_id" => a.block_id,
        "content" => "X"
      },
      %{"op" => "insert_after", "client_ref" => "y", "after_client_ref" => "x", "content" => "Y"},
      %{"op" => "move_after", "block_id" => z.block_id, "after_client_ref" => "y"}
    ]

    assert {:ok, %{inserted_block_ids: %{"x" => xid, "y" => yid}}} =
             save(d, c.first, %{"block_ops" => ops})

    proposals = proposals(d, c.owner)
    second = Enum.find(proposals, &(&1["block_id"] == yid))

    assert {:error, :validation_error, %{proposal_id: _}} =
             preview(c.owner, [entry(d, [second["id"]])])

    assert Repo.aggregate(ChangeSnapshot, :count) == 0

    input = entry(d, proposals |> Enum.map(& &1["id"]) |> Enum.reverse())
    assert {:ok, preview} = preview(c.owner, [input])
    assert {:ok, %{publications: [published]}} = publish(c.owner, [input], preview)
    revision = Repo.get!(DocumentRevision, published.current_revision_id) |> Repo.preload(:blocks)
    assert Enum.map(tl(revision.blocks), & &1.block_id) == [a.block_id, xid, yid, z.block_id]
    assert Repo.aggregate(WorkingCopy, :count) == 0
  end

  test "different authors cannot both claim the same immediate predecessor", c do
    for {a, b, second_op} <- [
          {c.first, c.second, "move"},
          {c.second, c.first, "move"},
          {c.first, c.second, "insert"}
        ] do
      d = document(c.owner, "Order", "# A\n\n# B\n\n# C\n\n# D\n\n# E\n")
      [_, first, _, _, fourth, fifth] = d.latest_revision.blocks
      {:ok, _} = save(d, a, %{"block_ops" => [move_after(fourth, first)]})

      second =
        if second_op == "move",
          do: move_after(fifth, first),
          else: %{
            "op" => "insert_after",
            "after_block_id" => first.block_id,
            "client_ref" => "x",
            "content" => "X"
          }

      {:ok, _} = save(d, b, %{"block_ops" => [second]})
      assert [first_proposal, second_proposal] = proposals(d, c.owner)
      ids = [first_proposal["id"], second_proposal["id"]]
      assert first_proposal["conflicting_proposal_ids"] == [second_proposal["id"]]
      assert second_proposal["conflicting_proposal_ids"] == [first_proposal["id"]]

      counts =
        Enum.map(
          [WorkingCopy, ChangeSnapshot, RevisionEvent, Receipt, Oban.Job, DocumentRevision],
          &Repo.aggregate(&1, :count)
        )

      for selection <- [ids, Enum.reverse(ids)] do
        input = entry(d, selection)
        assert {:error, :validation_error, %{conflict: _}} = preview(c.owner, [input])

        assert {:error, :validation_error, %{conflict: _}} =
                 Publication.publish(c.owner, %{
                   "commits" => [Map.put(input, "expected_selection", [])],
                   "preview_match" => String.duplicate("a", 64)
                 })
      end

      assert Repo.get!(DocumentRevision, d.latest_revision.id).is_latest

      assert counts ==
               Enum.map(
                 [
                   WorkingCopy,
                   ChangeSnapshot,
                   RevisionEvent,
                   Receipt,
                   Oban.Job,
                   DocumentRevision
                 ],
                 &Repo.aggregate(&1, :count)
               )
    end
  end

  test "publishing an insertion prefix keeps its own dependent insertion selectable with its ID",
       c do
    d = document(c.owner, "Order", "A")
    [_, a] = d.latest_revision.blocks

    {:ok, %{inserted_block_ids: %{"x" => x, "y" => y}}} =
      save(d, c.first, %{
        "block_ops" => [
          %{
            "op" => "insert_after",
            "after_block_id" => a.block_id,
            "client_ref" => "x",
            "content" => "X"
          },
          %{
            "op" => "insert_after",
            "after_client_ref" => "x",
            "client_ref" => "y",
            "content" => "Y"
          }
        ]
      })

    selected = Enum.find(proposals(d, c.owner), &(&1["block_id"] == x))
    input = entry(d, [selected["id"]])
    assert {:ok, preview} = preview(c.owner, [input])
    assert {:ok, %{publications: [published]}} = publish(c.owner, [input], preview)

    next_head =
      Repo.get!(DocumentRevision, published.current_revision_id) |> Repo.preload(:blocks)

    assert Enum.map(tl(next_head.blocks), & &1.block_id) == [a.block_id, x]
    next = %{d | latest_revision: next_head}

    assert {:ok, %{proposals: [remaining], meta: %{proposal_count: 1, pending_count: 0}}} =
             NativeProposals.review(d.id, c.owner)

    assert remaining["block_id"] == y and remaining["after_block_id"] == x
    input = entry(next, [remaining["id"]])
    assert {:ok, preview} = preview(c.owner, [input])
    assert {:ok, %{publications: [published]}} = publish(c.owner, [input], preview)
    final = Repo.get!(DocumentRevision, published.current_revision_id) |> Repo.preload(:blocks)
    assert Enum.map(tl(final.blocks), & &1.block_id) == [a.block_id, x, y]
    assert Repo.aggregate(WorkingCopy, :count) == 0
  end

  test "pin rechecks draft identity and does not make a fixed diff eligible across retirement",
       c do
    d = document(c.owner)
    {:ok, %{working_copy: original}} = save(d, c.first, %{"title" => "Unpublished"})
    first_id = proposal_id(d, c.owner, "title")
    assert {:ok, fixed} = Repo.transact(&WorkingCopies.pin_reference(&1, first_id))
    assert fixed.source_copy_id == original.id

    {:ok, _} = save(d, c.first, %{"title" => "Other"}, original)
    transient_id = proposal_id(d, c.owner, "title")
    %{version: edited} = Repo.get!(WorkingCopy, original.id)
    {:ok, _} = save(d, c.first, %{"title" => "Original"}, %{original | version: edited})
    {:ok, _} = save(d, c.first, %{"title" => "Unpublished"})

    refute proposal_id(d, c.owner, "title") == first_id
    assert {:error, :proposal_expired, _} = preview(c.owner, [entry(d, [first_id])])

    assert {:error, {:proposal_expired, _}} =
             Repo.transact(&WorkingCopies.pin_reference(&1, transient_id))

    assert {:ok, %{"id" => ^first_id, "after" => "Unpublished"}} = WorkingCopies.show(d, first_id)
  end

  test "expiry and actual outbox failure in the second article roll back the entire batch", c do
    a = document(c.owner)
    b = document(c.owner)
    {:ok, _} = save(a, c.first, %{"title" => "First"})
    {:ok, %{working_copy: copy}} = save(b, c.second, %{"title" => "Second"})
    first = entry(a, [proposal_id(a, c.owner, "title")])
    second = entry(b, [proposal_id(b, c.owner, "title")])
    assert {:ok, initial} = preview(c.owner, [first, second])
    {:ok, _} = save(b, c.second, %{"title" => "New second"}, copy)

    assert {:error, :proposal_expired, %{document_id: id}} =
             publish(c.owner, [first, second], initial)

    assert id == b.id
    assert Repo.aggregate(ChangeSnapshot, :count) == 0

    second = entry(b, [proposal_id(b, c.owner, "title")])
    assert {:ok, plan} = preview(c.owner, [first, second])

    Repo.query!(
      "ALTER TABLE bus_receipts ADD CONSTRAINT d2_batch_probe CHECK (type <> 'document.updated' OR payload->>'document_id' <> '#{b.id}')"
    )

    jobs = Repo.aggregate(Oban.Job, :count)
    assert {:error, :admission_unavailable, _} = publish(c.owner, [first, second], plan)
    assert Repo.aggregate(Oban.Job, :count) == jobs
    assert Repo.aggregate(ChangeSnapshot, :count) == 0
    assert Repo.aggregate(RevisionEvent, :count) == 2
    assert Repo.aggregate(WorkingCopy, :count) == 2
    for d <- [a, b], do: assert(Repo.get!(DocumentRevision, d.latest_revision.id).is_latest)
  end

  defp document(owner, title \\ "Original", body \\ "Original deadline") do
    {:ok, d} =
      NativeDocuments.create(owner, %{"scope" => "native", "title" => title, "markdown" => body})

    {:ok, locked} = set_lock(d, owner, true)
    locked
  end

  defp set_lock(d, actor, target),
    do:
      NativeDocuments.update_lock(
        d.id,
        actor,
        Map.merge(scope(d), %{"expected_locked" => d.locked, "locked" => target})
      )

  defp save(d, actor, attrs, copy \\ %{id: nil, version: 0}) do
    base =
      Map.merge(scope(d), %{
        "intent" => "proposal_only",
        "expected_mode" => "manual",
        "working_copy_id" => copy.id,
        "working_copy_version" => copy.version
      })

    NativeDocuments.update_content(d.id, actor, Map.merge(base, attrs))
  end

  defp move_after(block, anchor),
    do: %{"op" => "move_after", "block_id" => block.block_id, "after_block_id" => anchor.block_id}

  defp edit_block(block, content),
    do: %{"op" => "update", "block_id" => block.block_id, "content" => content}

  defp scope(d),
    do: %{
      "scope" => "native",
      "scope_binding_id" => d.scope_binding_id,
      "base_revision_id" => d.latest_revision.id
    }

  defp proposals(d, actor) do
    {:ok, %{proposals: proposals}} = NativeProposals.review(d.id, actor)
    proposals
  end

  defp proposal_id(d, actor, operation),
    do: Enum.find(proposals(d, actor), &(&1["operation"] == operation))["id"]

  defp entry(d, ids, attrs \\ %{}),
    do:
      Map.merge(
        scope(d),
        Map.merge(
          %{"document_id" => d.id, "proposal_ids" => ids, "expected_mode" => "manual"},
          attrs
        )
      )

  defp preview(actor, entries), do: Publication.preview(actor, %{"commits" => entries})

  defp publish(actor, entries, preview) do
    entries =
      Enum.zip_with(
        entries,
        preview.previews,
        &Map.put(&1, "expected_selection", &2.expected_selection)
      )

    Publication.publish(actor, %{"commits" => entries, "preview_match" => preview.preview_match})
  end

  defp annotation(d, owner),
    do:
      Repo.insert!(%Annotation{
        document_id: d.id,
        revision_id: d.latest_revision.id,
        actor_id: owner.id,
        content: "Confirm only this root"
      })
end
