defmodule RintoPMO.Documents.PendingResolutionsTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.{DirectUploadFixture, Documents, PendingResolutionFixture, Repo}

  alias RintoPMO.Attachments.{Attachment, Key, Storage, Upload}

  alias RintoPMO.Documents.{
    Document,
    DocumentRevision,
    NativeSelection,
    PendingResolution,
    PendingResolutions,
    RevisionEvent,
    WorkingCopy,
    WorkingDiff
  }

  setup do
    owner = insert(:human_profile)
    author = insert(:multica_agent)
    PendingResolutionFixture.seed(owner, author)
  end

  test "merge consumes one disabled author's pending; source persists, Creator is the operator",
       c do
    c.author |> change(enabled: false, archived_at: DateTime.utc_now()) |> Repo.update!()

    input =
      PendingResolutionFixture.command(
        c,
        "merge_publish",
        PendingResolutionFixture.insert(c.item["after"])
      )

    before = state()
    assert {:ok, preview} = PendingResolutions.preview(c.owner, c.doc.id, c.p, input)
    assert state() == before
    assert preview.source["source_copy_id"] == c.source.id
    assert preview.carrier.working_copy_id == c.blocker.working_copy_id
    assert preview.source["source_copy_id"] != preview.carrier.working_copy_id
    assert preview.effect["after_block_id"] == nil
    assert preview.after.markdown =~ "期限 14 天"

    assert {:ok, receipt} = confirm(c, input, preview)
    assert %{locked: true, remaining: %{pending_count: 0}, resolution: row} = receipt
    assert row.outcome == :merged_published
    assert row.resolved_by_actor_id == c.owner.id
    assert row.source["actor_id"] == c.author.id
    refute Map.has_key?(row.source, "before")
    assert row.after_revision_id == receipt.current_revision_id
    assert row.result_working_copy == nil
    head = PendingResolutionFixture.read_head(receipt.current_revision_id)
    assert head.parent_id == c.doc.latest_revision.id and head.creator_id == c.owner.id
    replacement = receipt.inserted_block_ids["replacement"]
    assert Enum.any?(head.blocks, &(&1.block_id == replacement and &1.actor_id == c.owner.id))
    refute Enum.any?(head.blocks, &(&1.block_id == c.target))
    assert Repo.aggregate(RevisionEvent, :count) == before.events + 1
    assert {:error, :stale_document, _} = confirm(c, input, preview)

    assert {:ok, %{locked: false, latest_revision: next}} =
             PendingResolutionFixture.lock(%{c.doc | latest_revision: head}, c.owner, false)

    assert next.id == head.id
    Repo.get!(Document, c.doc.id) |> change(archived_at: DateTime.utc_now()) |> Repo.update!()

    assert {:ok, %{data: [%{source: source, pending_id: id}]}} =
             PendingResolutions.list(c.owner, c.doc.id, %{"pending_id" => c.p})

    assert source["after"] == "期限 14 天\n" and id == c.p

    assert {:error, :forbidden, _} =
             PendingResolutions.list(Repo.get!(RintoPMO.Actors.Actor, c.author.id), c.doc.id, %{})
  end

  test "discard stays on the current head and can be read only by the owner or source", c do
    input = PendingResolutionFixture.command(c, "discard")
    assert {:error, :forbidden, _} = PendingResolutions.preview(c.author, c.doc.id, c.p, input)
    assert {:ok, preview} = PendingResolutions.preview(c.owner, c.doc.id, c.p, input)
    assert preview.before == preview.after
    before = state()
    assert {:ok, receipt} = confirm(c, input, preview)
    assert receipt.locked and receipt.current_revision_id == receipt.previous_revision_id
    assert receipt.resolution.outcome == :discarded
    assert state() == %{before | copies: before.copies - 1, receipts: before.receipts + 1}
    assert {:error, :working_copy_conflict, _} = confirm(c, input, preview)

    assert {:error, :working_copy_conflict, _} =
             PendingResolutionFixture.save(c.doc, c.author, own_attrs(c))

    assert {:ok, %{data: [%{outcome: :discarded}]}} =
             PendingResolutions.list(c.author, c.doc.id, %{})

    other = insert(:multica_agent)
    assert {:ok, %{data: []}} = PendingResolutions.list(other, c.doc.id, %{"pending_id" => c.p})

    assert {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}} =
             Repo.query(
               "INSERT INTO document_pending_resolutions SELECT * FROM document_pending_resolutions WHERE document_id = $1",
               [Ecto.UUID.dump!(c.doc.id)],
               mode: :savepoint
             )

    assert {:error, %Postgrex.Error{postgres: %{pg_code: "23000"}}} =
             Repo.query(
               "DELETE FROM document_pending_resolutions WHERE document_id = $1",
               [Ecto.UUID.dump!(c.doc.id)],
               mode: :savepoint
             )
  end

  test "merging a never-published insertion retains the source's allocated block ID", c do
    p =
      PendingResolutionFixture.seed(c.owner, c.author, fn target ->
        %{
          "op" => "insert_after",
          "after_block_id" => target,
          "client_ref" => "once",
          "content" => "Original insertion"
        }
      end)

    source_id = p.item["block_id"]
    assert p.item["operation"] == "insert"

    input =
      PendingResolutionFixture.command(
        p,
        "merge_publish",
        PendingResolutionFixture.insert("Original insertion")
      )

    assert {:ok, preview} = PendingResolutions.preview(c.owner, p.doc.id, p.p, input)

    assert {:ok, %{inserted_block_ids: %{"replacement" => ^source_id}, current_revision_id: id}} =
             confirm(p, input, preview)

    assert Enum.any?(PendingResolutionFixture.read_head(id).blocks, &(&1.block_id == source_id))
  end

  test "a merge that invalidates a draft's moved predecessor also preserves its dependent as pending",
       c do
    [a, b, predecessor, d] =
      Enum.map(~w(A B C D), fn content ->
        %{"block_id" => UUIDv7.generate(), "actor_id" => c.author.id, "content" => content}
      end)

    base = %{"title" => "Doc", "blocks" => [a, b, predecessor, d]}
    intended = %{base | "blocks" => [a, d, predecessor, b]}
    published = %{base | "blocks" => [predecessor, a, b, d]}
    copy = Repo.get!(WorkingCopy, c.blocker.working_copy_id)

    draft = %{
      copy: copy,
      body: intended,
      changes: WorkingDiff.changes(base, intended),
      pending: copy.pending
    }

    assert [%{body: ^published, changes: [], new_pending: pending}] =
             NativeSelection.rebase_after_merge(base, published, [draft])

    assert Enum.map(pending, & &1["block_id"]) == [predecessor["block_id"], b["block_id"]]
  end

  test "same-head transfer keeps the immutable fact but hides it from requirement scope", c do
    input = PendingResolutionFixture.command(c, "discard")
    assert {:ok, preview} = PendingResolutions.preview(c.owner, c.doc.id, c.p, input)
    assert {:ok, _} = confirm(c, input, preview)
    assert {:ok, _} = PendingResolutionFixture.lock(c.doc, c.owner, false)
    requirement = insert(:requirement)

    attrs =
      Map.merge(PendingResolutionFixture.scope(c.doc), %{
        "expected_mode" => "direct",
        "expected_requirement_id" => nil,
        "requirement_id" => requirement.id
      })

    assert {:ok, _} = Documents.ScopeTransfer.perform(c.doc.id, c.owner, attrs)

    assert {:error, :not_found, _} =
             PendingResolutions.list(c.owner, c.doc.id, %{"pending_id" => c.p})

    assert {:error, :document_scope_conflict, _} = confirm(c, input, preview)
    assert Repo.aggregate(PendingResolution, :count) == 1
  end

  test "own save and another person's confirmation cannot both resolve the same item", c do
    input = PendingResolutionFixture.command(c, "discard")
    assert {:ok, preview} = PendingResolutions.preview(c.owner, c.doc.id, c.p, input)
    attrs = own_attrs(c) |> Map.put("title", "still a draft")
    bad = Map.put(attrs, "resolve_pending_ids", [c.p, UUIDv7.generate()])
    before = state()
    assert {:error, :validation_error, _} = PendingResolutionFixture.save(c.doc, c.author, bad)
    assert state() == before

    assert {:ok,
            %{
              outcome: :working_copy_saved,
              pending_resolutions: [record],
              working_copy: %{id: id, version: version, pending: []}
            }} =
             PendingResolutionFixture.save(c.doc, c.author, attrs)

    assert id == c.blocker.working_copy_id and version == c.blocker.working_copy_version + 1

    assert record.outcome == :saved_by_author and record.result.title_changed and
             not record.result.body_changed

    assert record.source["actor_id"] == record.resolved_by_actor_id
    assert record.before_revision_id == record.after_revision_id
    assert {:error, :working_copy_conflict, _} = confirm(c, input, preview)

    assert {:error, :unpublished_changes, %{proposal_count: 1, pending_count: 0}} =
             PendingResolutionFixture.lock(c.doc, c.owner, false)
  end

  test "withdrawn credential rejects the protected write even with a formerly admitted actor",
       c do
    credential =
      Repo.insert!(%RintoPMO.MCPCredentials.Credential{
        actor_id: c.author.id,
        issued_by_id: c.owner.id,
        capability_keys: ["tool:document-update_content"],
        digest: :binary.copy(<<7>>, 32)
      })

    assert :ok = RintoPMO.MCPCredentials.revoke(c.owner, credential.id)

    attrs =
      Map.merge(
        PendingResolutionFixture.scope(c.doc),
        Map.merge(own_attrs(c), %{"intent" => "proposal_only", "expected_mode" => "manual"})
      )

    assert {:error, :forbidden, _} =
             Documents.update_scoped_content(c.doc, c.author, attrs, {:mcp, credential.id})

    assert Repo.aggregate(PendingResolution, :count) == 0
  end

  test "attachment preview checks DB only and a competing promotion invalidates the preview", c do
    with_storage_adapter()
    upload = upload(c.owner)
    markdown = "Read [file](rinto://attachment/#{Key.from_record(upload)})"

    input =
      PendingResolutionFixture.command(
        c,
        "merge_publish",
        PendingResolutionFixture.insert(markdown)
      )

    assert {:ok, preview} = PendingResolutions.preview(c.owner, c.doc.id, c.p, input)

    Repo.insert!(%Attachment{
      id: upload.id,
      actor_id: c.owner.id,
      extension: upload.extension,
      mime_type: upload.content_type,
      byte_size: 10
    })

    Repo.delete!(upload)
    before = state()
    assert {:error, :publication_preview_changed, _} = confirm(c, input, preview)
    assert state() == before
  end

  test "another author's staged upload is not authorized by publishing or own-write permissions",
       c do
    with_storage_adapter()
    upload = upload(c.author)
    text = "[file](rinto://attachment/#{Key.from_record(upload)})"

    input =
      PendingResolutionFixture.command(c, "merge_publish", PendingResolutionFixture.insert(text))

    before = state()

    assert {:error, :unresolvable_references, _} =
             PendingResolutions.preview(c.owner, c.doc.id, c.p, input)

    assert {:error, :unresolvable_references, _} =
             PendingResolutions.confirm(
               c.owner,
               c.doc.id,
               c.p,
               Map.merge(input, %{"action" => "confirm", "preview_match" => "old"})
             )

    assert state() == before
    refute Repo.get(Attachment, upload.id)
  end

  test "copy may have happened but event admission failure rolls back binding, head and receipt",
       c do
    with_storage_adapter()
    upload = upload(c.owner)
    text = "[file](rinto://attachment/#{Key.from_record(upload)})"

    input =
      PendingResolutionFixture.command(c, "merge_publish", PendingResolutionFixture.insert(text))

    assert {:ok, preview} = PendingResolutions.preview(c.owner, c.doc.id, c.p, input)
    before = state()
    test_pid = self()

    Req.Test.expect(Storage, 3, fn conn ->
      case {conn.method, conn.request_path} do
        {"HEAD", "/test-bucket/attachment-uploads/" <> _} ->
          fixture_metadata(conn, false)

        {"PUT", "/test-bucket/attachments/" <> _} ->
          send(test_pid, :copy_requested)
          Plug.Conn.send_resp(conn, 200, "")

        {"HEAD", "/test-bucket/attachments/" <> _} ->
          fixture_metadata(conn, true)
      end
    end)

    Repo.query!(
      "ALTER TABLE bus_receipts ADD CONSTRAINT pending_resolution_event_probe CHECK (type <> 'document.updated' OR payload->>'document_id' <> '#{c.doc.id}') NOT VALID"
    )

    assert {:error, :admission_unavailable, _} = confirm(c, input, preview)
    assert_received :copy_requested
    assert state() == before
    refute Repo.get(Attachment, upload.id)
    assert Repo.get(Upload, upload.id)
    assert Repo.get!(WorkingCopy, c.blocker.working_copy_id).pending == [c.item]
  end

  test "expired upload after preview cannot be published", c do
    with_storage_adapter()
    upload = upload(c.owner)
    text = "[file](rinto://attachment/#{Key.from_record(upload)})"

    input =
      PendingResolutionFixture.command(c, "merge_publish", PendingResolutionFixture.insert(text))

    assert {:ok, preview} = PendingResolutions.preview(c.owner, c.doc.id, c.p, input)
    upload |> change(bind_expires_at: DateTime.add(DateTime.utc_now(), -60)) |> Repo.update!()
    assert {:error, :unresolvable_references, _} = confirm(c, input, preview)
    assert Repo.aggregate(PendingResolution, :count) == 0
    refute Repo.get(Attachment, upload.id)
  end

  defp confirm(c, input, preview),
    do:
      PendingResolutions.confirm(
        c.owner,
        c.doc.id,
        c.p,
        PendingResolutionFixture.confirm(input, preview)
      )

  defp own_attrs(c),
    do: %{
      "working_copy_id" => c.blocker.working_copy_id,
      "working_copy_version" => c.blocker.working_copy_version,
      "resolve_pending_ids" => [c.p]
    }

  defp state,
    do: %{
      revisions: Repo.aggregate(DocumentRevision, :count),
      events: Repo.aggregate(RevisionEvent, :count),
      copies: Repo.aggregate(WorkingCopy, :count),
      receipts: Repo.aggregate(PendingResolution, :count),
      jobs: Repo.aggregate(Oban.Job, :count)
    }

  defp with_storage_adapter do
    old = Application.get_env(:rinto_pmo, :attachment_direct_upload)
    Application.put_env(:rinto_pmo, :attachment_direct_upload, DirectUploadFixture)
    Req.Test.stub(Storage, fn _ -> flunk("authorization/preview must not invoke storage") end)

    on_exit(fn ->
      if old,
        do: Application.put_env(:rinto_pmo, :attachment_direct_upload, old),
        else: Application.delete_env(:rinto_pmo, :attachment_direct_upload)
    end)
  end

  defp fixture_metadata(conn, bound?) do
    conn =
      conn
      |> Plug.Conn.put_resp_header("content-length", "10")
      |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
      |> Plug.Conn.put_resp_header("etag", "fixture-object")

    conn =
      if bound?,
        do: Plug.Conn.put_resp_header(conn, "x-fixture-source", "fixture-object"),
        else: conn

    Plug.Conn.send_resp(conn, 200, "")
  end

  defp upload(actor),
    do:
      Repo.insert!(%Upload{
        actor_id: actor.id,
        purpose: :general,
        extension: "bin",
        content_type: "application/octet-stream",
        bind_expires_at: DateTime.add(DateTime.utc_now(), 300)
      })
end
