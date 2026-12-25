defmodule RintoPMO.Documents.D2ScopeTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.Documents

  alias RintoPMO.Documents.{
    ContentBlocks,
    Document,
    DocumentBlock,
    DocumentRevision,
    NativeDocuments,
    RevisionEvent,
    ScopeTransfer,
    WorkingCopy
  }

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.References.Resolver

  setup do
    %{actor: insert(:human_profile), requirement: insert(:requirement)}
  end

  test "binding changes on the same head and same eventual requirement; the old request cannot replay",
       c do
    {:ok, original} =
      NativeDocuments.create(c.actor, %{
        "scope" => "native",
        "title" => "Title",
        "markdown" => "# H1\n\nBody  \n"
      })

    head = original.latest_revision.id

    attach =
      Map.merge(inputs(original), %{
        "expected_mode" => "direct",
        "requirement_id" => c.requirement.id,
        "expected_requirement_id" => nil
      })

    assert {:ok, req_document} = ScopeTransfer.perform(original.id, c.actor, attach)
    assert req_document.latest_revision.id == head and req_document.status == :draft
    assert req_document.scope_binding_id != original.scope_binding_id

    assert {:error, :document_scope_conflict, _} =
             ScopeTransfer.perform(original.id, c.actor, attach)

    assert {:error, :document_scope_conflict, _} =
             Documents.update_scoped_content(
               original,
               c.actor,
               Map.merge(inputs(original), %{
                 "intent" => "publish_now",
                 "expected_mode" => "direct",
                 "title" => "Old independent input"
               })
             )

    req_before = inputs(req_document)

    remove =
      Map.merge(req_before, %{
        "expected_mode" => "direct",
        "requirement_id" => nil,
        "expected_status" => "draft"
      })

    assert {:ok, back} = ScopeTransfer.perform(original.id, c.actor, remove)
    assert back.latest_revision.id == head and back.status == nil and back.locked == false

    assert {:ok, again} =
             ScopeTransfer.perform(original.id, c.actor, Map.merge(attach, inputs(back)))

    assert again.latest_revision.id == head and again.requirement_id == c.requirement.id

    assert again.scope_binding_id not in [
             original.scope_binding_id,
             req_document.scope_binding_id,
             back.scope_binding_id
           ]

    assert {:error, :document_scope_conflict, _} =
             Documents.update_scoped_content(
               again,
               c.actor,
               Map.put(req_before, "title", "Stale attachment")
             )

    assert {:ok, %{outcome: :published, revision: revision}} =
             Documents.update_scoped_content(
               again,
               c.actor,
               Map.put(inputs(again), "title", "Updated")
             )

    assert revision.creator_id == c.actor.id
    assert {"Updated", "# H1\n\nBody  \n"} = ContentBlocks.title_and_markdown(revision.blocks)
    assert Repo.aggregate(RevisionEvent, :count) == 2
    # A D2 layout used by a requirement is not projected to ordinary updated.
    assert ["document.created"] == Repo.all(from r in Receipt, select: r.type)
  end

  test "legacy requirement draft and formal packets are selected from locked state, not inferred from missing fields",
       c do
    {:ok, d} =
      Documents.create_document(%{
        actor_id: c.actor.id,
        title: "Legacy title",
        markdown: "Body",
        requirement_id: c.requirement.id
      })

    base = inputs(d)

    assert {:ok, %{outcome: :unchanged}} =
             Documents.update_scoped_content(d, c.actor, Map.put(base, "title", "Legacy title"))

    assert {:error, :intent_required, _} =
             Documents.update_scoped_content(d, c.actor, %{
               "base_revision_id" => d.latest_revision.id,
               "title" => "Without scope"
             })

    for {key, value} <- [
          {"working_copy_id", nil},
          {"working_copy_version", 0},
          {"resolve_pending_ids", []}
        ] do
      assert {:error, :validation_error, _} =
               Documents.update_scoped_content(
                 d,
                 c.actor,
                 Map.merge(base, %{"title" => "Mixed", key => value})
               )
    end

    assert {:error, :publish_mode_conflict, _} =
             Documents.update_scoped_content(
               d,
               c.actor,
               Map.merge(base, %{
                 "intent" => "proposal_only",
                 "expected_mode" => "manual",
                 "title" => "Not a draft save"
               })
             )

    assert {:ok, %{outcome: :published, revision: revision}} =
             Documents.update_scoped_content(
               d,
               c.actor,
               Map.merge(base, %{
                 "intent" => "publish_now",
                 "expected_mode" => "direct",
                 "title" => "Second version"
               })
             )

    {:ok, _} = Documents.formalize_document(d)
    d = Documents.get_document!(d.id)

    assert {:ok, %{outcome: :working_copy_saved}} =
             Documents.update_scoped_content(
               d,
               c.actor,
               Map.merge(inputs(d), %{
                 "title" => "Only my draft",
                 "expected_mode" => "manual",
                 "intent" => "proposal_only",
                 "working_copy_id" => nil,
                 "working_copy_version" => 0
               })
             )

    assert Repo.aggregate(WorkingCopy, :count) == 1
    assert Repo.get!(DocumentRevision, revision.id).is_latest
    {:ok, applied} = Documents.apply_document(d)

    assert {:error, :document_read_only, %{}} =
             Documents.update_scoped_content(
               applied,
               c.actor,
               Map.put(inputs(applied), "title", "Must refuse")
             )
  end

  test "dedicated rows are not visible by the general document identity or scoped write", c do
    hidden =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    revision = Repo.insert!(%DocumentRevision{document_id: hidden.id, creator_id: c.actor.id})

    block =
      Repo.insert!(%DocumentBlock{
        revision_id: revision.id,
        role: :title,
        position: 0,
        block_id: UUIDv7.generate(),
        actor_id: c.actor.id,
        content: "Only through its owning domain"
      })

    assert_raise Ecto.NoResultsError, fn -> Documents.get_document!(hidden.id) end
    assert {:error, :not_found, %{}} = Documents.update_scoped_content(hidden, c.actor, %{})

    assert {:ok, [document, logical_block]} =
             Resolver.resolve([
               "rinto://document/#{hidden.id}",
               "rinto://block/#{block.block_id}"
             ])

    for result <- [document, logical_block] do
      assert result.state == :broken
      assert is_nil(result.document_id) and is_nil(result.title) and is_nil(result.excerpt)
    end
  end

  defp inputs(d) do
    if d.requirement_id do
      %{
        "scope" => "requirement",
        "scope_binding_id" => d.scope_binding_id,
        "base_revision_id" => d.latest_revision.id,
        "expected_requirement_id" => d.requirement_id
      }
    else
      %{
        "scope" => "native",
        "scope_binding_id" => d.scope_binding_id,
        "base_revision_id" => d.latest_revision.id
      }
    end
  end
end
