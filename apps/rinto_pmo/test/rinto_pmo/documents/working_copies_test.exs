defmodule RintoPMO.Documents.WorkingCopiesTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.{Annotations, Documents, References.Resolver}
  alias RintoPMO.Documents.{ChangeCache, ChangeSnapshot, WorkingCopies}

  setup do
    owner = insert(:human_profile)
    al = insert(:multica_agent)
    bo = insert(:multica_agent)
    requirement = insert(:requirement)

    {:ok, draft} =
      Documents.create_document(%{
        title: "Retention",
        markdown: "七 days\n\n## Second\n\n## Third",
        actor_id: owner.id,
        kind: :spec,
        requirement_id: requirement.id
      })

    base = Documents.get_document!(draft.id).latest_revision
    {:ok, formal} = Documents.formalize_document(draft)
    %{owner: owner, al: al, bo: bo, formal: formal, base: base, requirement: requirement}
  end

  test "mixed actor selection creates one revision and rebases only remaining intent", c do
    [_title, first, second, third] = c.base.blocks

    assert {:ok, copy} =
             save(c, c.al, 0, [rewrite(first, "14 days"), rewrite(second, "Al second")])

    assert {:ok, old} = review(c)
    old_id = proposal(old, c.al, first)["id"]
    old_second_id = proposal(old, c.al, second)["id"]

    assert {:ok, newer} = save(c, c.al, 1, [rewrite(first, "30 days")])
    assert newer["id"] == copy["id"]
    assert {:error, :working_copy_conflict, %{current_version: 2}} = save(c, c.al, 1, [])
    assert {:ok, _} = save(c, c.bo, 0, [rewrite(first, "90 days"), rewrite(third, "Bo third")])

    assert {:ok, current} = review(c)
    assert length(current) == 4
    a = proposal(current, c.al, first)
    b = proposal(current, c.bo, first)
    b3 = proposal(current, c.bo, third)
    assert a["before"] == "七 days\n\n"
    assert a["after"] == "30 days"
    assert a["id"] != old_id
    second_now = proposal(current, c.al, second)
    assert second_now["id"] != old_second_id
    assert second_now["after"] == proposal(old, c.al, second)["after"]
    assert a["conflicting_proposal_ids"] == [b["id"]]
    assert b3["conflicting_proposal_ids"] == []
    assert {:error, :human_publication_required, _} = publish(c, c.al, [a["id"]])
    assert {:error, :proposal_expired, %{proposal_id: ^old_id}} = publish(c, c.owner, [old_id])

    assert {:error, :proposal_expired, %{proposal_id: ^old_second_id}} =
             publish(c, c.owner, [old_second_id])

    assert {:error, :conflicting_selection, _} = publish(c, c.owner, [a["id"], b["id"]])
    assert [%{id: id}] = Documents.list_revisions(c.formal)
    assert id == c.base.id

    assert {:ok, %{revision: rev}} = publish(c, c.owner, [b3["id"], a["id"]])
    assert rev.parent_id == c.base.id
    body = Enum.filter(rev.blocks, &(&1.role == :body))
    assert Enum.map(body, & &1.content) == ["30 days", "## Second\n\n", "Bo third"]
    assert Enum.map(body, & &1.actor_id) == [c.al.id, c.owner.id, c.bo.id]
    doc = Documents.get_document!(c.formal.id)
    assert {doc.status, doc.kind, doc.requirement_id} == {:formal, :spec, c.requirement.id}
    assert {:ok, rebased_al} = read(doc, c.al)
    assert rebased_al["id"] != newer["id"]
    assert rebased_al["base_revision_id"] == rev.id
    assert contents(rebased_al) == ["30 days", "Al second", "Bo third"]
    assert {:ok, rebased_bo} = read(doc, c.bo)
    assert contents(rebased_bo) == ["90 days", "## Second\n\n", "Bo third"]
    assert {:ok, remaining} = review(c)
    assert length(remaining) == 2
    assert proposal(remaining, c.bo, first)["before"] == "30 days"

    assert {:error, :stale_document, %{current_revision_id: current_id}} =
             publish(c, c.owner, [b["id"]])

    assert current_id == rev.id
  end

  test "identical outcomes do not contend or create unnecessary successor copies", c do
    [_title, first | _] = c.base.blocks
    for actor <- [c.al, c.bo], do: assert({:ok, _} = save(c, actor, 0, [rewrite(first, "same")]))

    assert {:ok, changes} = review(c)
    assert Enum.map(changes, & &1["conflicting_proposal_ids"]) == [[], []]
    assert {:ok, _} = publish(c, c.owner, [hd(changes)["id"]])
    assert {:ok, []} = review(c)
    assert {:ok, %{"id" => nil, "version" => 0}} = read(c.formal, c.bo)
  end

  test "unlocatable changes survive as pending and require explicit handling", c do
    [_title, first | _] = c.base.blocks
    assert {:ok, _} = save(c, c.al, 0, [rewrite(first, "Unpublished")])
    assert {:ok, _} = save(c, c.bo, 0, [%{"op" => "delete", "block_id" => first.block_id}])
    assert {:ok, rows} = review(c)
    assert {:ok, %{revision: next}} = publish(c, c.owner, [proposal(rows, c.bo, first)["id"]])
    assert {:ok, copy} = read(c.formal, c.al)

    assert [%{"after" => "Unpublished", "id" => pending_id, "base_revision_id" => old_id}] =
             copy["pending"]

    assert old_id == c.base.id
    assert contents(copy) == ["## Second\n\n", "## Third"]

    assert {:ok, handled} =
             edit(c.formal, c.al, %{
               "base_revision_id" => next.id,
               "working_copy_version" => copy["version"],
               "block_ops" => [],
               "resolve_pending_ids" => [pending_id]
             })

    assert handled["pending"] == []
  end

  test "fixed references and body/diff threads survive edits, eviction and publication", c do
    [_title, first | _] = c.base.blocks

    assert {:ok, note} =
             Annotations.create_annotation(c.formal, %{
               actor_id: c.owner.id,
               revision_id: c.base.id,
               block_id: first.block_id,
               selection: %{"start" => 0, "end" => 3, "quote" => "七"},
               content: "Old body"
             })

    assert note.selected_text == "七"

    assert {:ok, doc_note} =
             Annotations.create_annotation(c.formal, %{
               actor_id: c.al.id,
               revision_id: c.base.id,
               content: "Whole document"
             })

    assert doc_note.block_id == nil

    assert {:ok, _} = save(c, c.al, 0, [rewrite(first, "30 days")])
    assert {:ok, [change]} = review(c)
    id = change["id"]

    assert {:error, :validation_error, _} =
             Annotations.create_annotation(c.formal, %{
               actor_id: c.bo.id,
               proposal_id: id,
               side: "after",
               selection: %{"start" => 0, "end" => 100},
               content: "invalid"
             })

    refute Repo.get(ChangeSnapshot, id)

    assert {:ok, thread} =
             Annotations.create_annotation(c.formal, %{
               actor_id: c.bo.id,
               proposal_id: id,
               side: "after",
               selection: %{"start" => 0, "end" => 2, "quote" => "30"},
               content: "Why 30?"
             })

    assert thread.change_snapshot_id == id
    assert thread.selected_text == "30"
    assert {:ok, pinned} = WorkingCopies.pin(c.formal, id)
    assert pinned["id"] == id
    assert {:ok, _} = Annotations.create_reply(thread, %{actor_id: c.al.id, content: "Evidence"})

    assert {:ok, _} = save(c, c.al, 1, [rewrite(first, "60 days")])
    assert {:ok, [%{"id" => ephemeral}]} = review(c)
    Agent.update(ChangeCache, &Map.delete(&1, c.formal.id))

    assert {:error, :proposal_expired, %{proposal_id: ^ephemeral}} =
             WorkingCopies.show(c.formal, ephemeral)

    assert {:ok, [%{state: :ok, excerpt: "30 days"}]} = Resolver.resolve([pinned["uri"]])
    assert {:ok, [%{"id" => fresh}]} = review(c)
    assert fresh != ephemeral

    assert {:ok, new_thread} =
             Annotations.create_annotation(c.formal, %{
               actor_id: c.bo.id,
               proposal_id: fresh,
               content: "Why 60?"
             })

    assert {:ok, %{revision: new_revision}} = publish(c, c.owner, [fresh])

    assert {:ok, %{"after" => "30 days", "published_revision_id" => nil}} =
             WorkingCopies.show(c.formal, id)

    assert {:ok, %{"after" => "60 days", "published_revision_id" => published_id}} =
             WorkingCopies.show(c.formal, fresh)

    assert published_id == new_revision.id

    rows = Annotations.list_annotations(c.formal, %{block_id: first.block_id})
    assert MapSet.new(rows, & &1.id) == MapSet.new([note.id, thread.id, new_thread.id])
    assert Annotations.get_annotation!(c.formal, note.id).block_text == "七 days\n\n"
    assert [%{content: "Evidence"}] = Annotations.get_annotation!(c.formal, thread.id).replies
  end

  test "publishing one insertion keeps later parts of its run and their order", c do
    [_title, first, second, third] = c.base.blocks
    insert_a = UUIDv7.generate()
    insert_b = UUIDv7.generate()

    assert {:ok, _} =
             save(c, c.al, 0, [
               %{
                 "op" => "insert_after",
                 "after_block_id" => first.block_id,
                 "block_id" => insert_a,
                 "content" => "New A"
               },
               %{
                 "op" => "insert_after",
                 "after_block_id" => insert_a,
                 "block_id" => insert_b,
                 "content" => "New B"
               },
               %{
                 "op" => "move_after",
                 "after_block_id" => second.block_id,
                 "block_id" => first.block_id
               }
             ])

    assert {:ok, current} = review(c)
    assert [%{"id" => selected}] = Enum.filter(current, &(&1["block_id"] == insert_a))
    assert {:ok, %{revision: revision}} = publish(c, c.owner, [selected])

    assert Enum.map(Enum.filter(revision.blocks, &(&1.role == :body)), & &1.block_id) == [
             insert_a,
             first.block_id,
             second.block_id,
             third.block_id
           ]

    assert {:ok, copy} = read(c.formal, c.al)
    assert contents(copy) == ["New A", "New B", "## Second\n\n", "七 days\n\n", "## Third"]
    assert copy["pending"] == []
  end

  test "text citations in document bodies, annotations and replies pin in the write transaction",
       c do
    [_title, first, second, third] = c.base.blocks

    assert {:ok, _} =
             save(c, c.al, 0, [
               rewrite(first, "One"),
               rewrite(second, "Two"),
               rewrite(third, "Three")
             ])

    assert {:ok, rows} = review(c)
    [a, b, d] = Enum.map([first, second, third], &proposal(rows, c.al, &1)["id"])
    escaped = "rinto://proposal/ffffffff-ffff-7fff-bfff-ffffffffffff"
    cite = fn id -> "[choice](rinto://proposal/#{id})" end
    note = %{revision_id: c.base.id, actor_id: c.bo.id, content: cite.(a)}

    assert {:error, :proposal_expired, _} =
             Annotations.create_annotation(c.formal, %{
               note
               | content: cite.(a) <> " [expired](#{escaped})"
             })

    refute Repo.get(ChangeSnapshot, a)
    assert {:ok, %{"captured_at" => nil}} = WorkingCopies.show(c.formal, a)

    assert {:ok, thread} = Annotations.create_annotation(c.formal, note)
    assert {:ok, _} = Annotations.create_reply(thread, %{actor_id: c.al.id, content: cite.(b)})

    assert {:ok, draft} =
             Documents.create_document(%{
               actor_id: c.owner.id,
               requirement_id: c.requirement.id,
               kind: :general,
               title: "Citations"
             })

    assert {:ok, %{outcome: :published}} =
             Documents.update_content(draft, c.owner, %{
               "base_revision_id" => draft.latest_revision.id,
               "block_ops" => [
                 %{"op" => "insert_after", "after_block_id" => nil, "content" => cite.(d)}
               ]
             })

    assert {:ok, %{"captured_at" => %DateTime{}}} = WorkingCopies.show(c.formal, a)
    Agent.update(ChangeCache, &Map.delete(&1, c.formal.id))

    for {id, expected} <- [{a, "One"}, {b, "Two"}, {d, "Three"}] do
      assert {:ok, %{"id" => ^id, "after" => ^expected, "captured_at" => %DateTime{}}} =
               WorkingCopies.show(c.formal, id)
    end
  end

  defp read(document, actor) do
    fresh = Documents.get_document!(document.id)

    case WorkingCopies.read_current(Repo, fresh, fresh.latest_revision, {:own_copy, actor.id}) do
      [copy] -> {:ok, copy}
      other -> {:error, other}
    end
  end

  defp edit(document, actor, attrs) do
    with {:ok, %{outcome: :working_copy_saved, working_copy: copy}} <-
           Documents.update_content(document, actor, attrs),
         do: {:ok, copy}
  end

  defp review(c) do
    with {:ok, %{proposals: rows}} <- WorkingCopies.review(c.formal), do: {:ok, rows}
  end

  defp contents(copy), do: Enum.map(copy["blocks"], & &1["content"])

  defp save(c, actor, version, ops) do
    edit(c.formal, actor, %{
      "base_revision_id" => c.base.id,
      "working_copy_version" => version,
      "block_ops" => ops
    })
  end

  defp rewrite(block, content),
    do: %{"op" => "update", "block_id" => block.block_id, "content" => content}

  defp proposal(changes, actor, block),
    do: Enum.find(changes, &(&1["actor_id"] == actor.id and &1["block_id"] == block.block_id))

  defp publish(c, actor, ids) do
    Documents.commit_proposals(c.formal, %{
      actor_id: actor.id,
      base_revision_id: c.base.id,
      proposal_ids: ids
    })
  end
end
