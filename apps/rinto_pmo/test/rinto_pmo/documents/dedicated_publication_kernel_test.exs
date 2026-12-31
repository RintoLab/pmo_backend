defmodule RintoPMO.Documents.DedicatedPublicationKernelTest do
  use RintoPMO.DataCase, async: false

  import Ecto.Query

  alias RintoPMO.Documents

  alias RintoPMO.Documents.{
    ContentBlocks,
    ContentRevision,
    Document,
    DocumentLabel,
    NativeDocuments,
    NativeProposals,
    OwnerPolicy,
    PendingResolution,
    PendingResolutions,
    Publication,
    Scope,
    ScopeTransfer
  }

  alias RintoPMO.EventBus.Receipt
  alias RintoPMO.Knowledge.Labels
  alias RintoPMO.Properties

  setup do
    owner = insert(:human_profile, name: "Owner")
    author_a = insert(:multica_agent, name: "Author A")
    author_b = insert(:multica_agent, name: "Author B")
    %{owner: owner, author_a: author_a, author_b: author_b}
  end

  defp create_synthetic_dedicated_doc!(actor, title, markdown) do
    Repo.transact(fn repo ->
      {:ok, doc} = repo.insert(Document.new_dedicated())
      {:ok, source} = ContentBlocks.source(title, markdown)
      blocks = ContentBlocks.initialize(source, actor.id)
      {:ok, head} = ContentRevision.append(repo, actor, {doc, nil}, blocks, :create)
      {:ok, {doc, head}}
    end)
    |> then(fn {:ok, result} -> result end)
  end

  defp run_in_tx(fun) do
    case Repo.transact(fun) do
      {:ok, value} -> {:ok, value}
      {:error, {code, details}} -> {:error, code, details}
      {:error, reason} -> {:error, reason}
    end
  end

  describe "migration trigger, CHECK constraint and internal lookup separation" do
    test "legacy INSERT with locked=NULL is normalized to false, while UPDATE to NULL is rejected",
         %{owner: owner} do
      doc_id = UUIDv7.generate()
      raw_id = Ecto.UUID.dump!(doc_id)
      now = DateTime.utc_now()

      # Simulate old writer inserting dedicated document with locked = NULL
      Repo.query!(
        """
        INSERT INTO documents (id, is_native, content_format, locked, pin, inserted_at, updated_at)
        VALUES ($1, false, 'blocks_v2', NULL, false, $2, $2)
        """,
        [raw_id, now]
      )

      fetched = Documents.get_document(doc_id)
      assert %Document{id: ^doc_id, is_native: false, locked: false} = fetched
      assert Scope.effective_mode(fetched) == :direct

      # Business native lookup still refuses dedicated documents
      assert_raise Ecto.NoResultsError, fn -> Documents.get_document!(doc_id) end

      # UPDATE to locked=NULL must NOT be silently coerced; CHECK constraint rejects it
      assert_raise Postgrex.Error, ~r/documents_content_scope_check/, fn ->
        Repo.query!("UPDATE documents SET locked = NULL WHERE id = $1", [raw_id])
      end

      # Dedicated pin=true remains forbidden by CHECK constraint
      assert_raise Postgrex.Error, ~r/documents_content_scope_check/, fn ->
        Repo.query!("UPDATE documents SET pin = true WHERE id = $1", [raw_id])
      end

      # Invalid UUID returns nil for internal get_document/1
      assert Documents.get_document("not-a-uuid") == nil
      assert Documents.get_document(UUIDv7.generate()) == nil

      # Existing native entry points refuse dedicated doc IDs
      {doc, head} = create_synthetic_dedicated_doc!(owner, "Ded", "Body")

      assert {:error, :not_found, %{}} =
               NativeDocuments.update_lock(doc.id, owner, %{
                 "scope" => "native",
                 "scope_binding_id" => nil,
                 "base_revision_id" => head.id,
                 "locked" => true,
                 "expected_locked" => false
               })

      assert {:error, :not_found, %{}} = NativeProposals.review(doc.id, owner)

      assert {:error, :not_found, %{}} =
               Publication.preview(owner, %{
                 "commits" => [
                   %{
                     "document_id" => doc.id,
                     "scope" => "native",
                     "scope_binding_id" => nil,
                     "base_revision_id" => head.id,
                     "expected_mode" => "manual",
                     "proposal_ids" => [UUIDv7.generate()]
                   }
                 ]
               })
    end

    test "policy gate denies lock toggling for real dedicated hosts (e.g. Fact) while allowing :native" do
      assert OwnerPolicy.lock_mode_allowed?(:native) == true
      assert OwnerPolicy.lock_mode_allowed?(:fact) == false
      assert OwnerPolicy.lock_mode_allowed?(:habit) == false
      assert OwnerPolicy.lock_mode_allowed?(:draft_book) == false
      assert OwnerPolicy.lock_mode_allowed?(:requirement_body) == false
      assert OwnerPolicy.lock_mode_allowed?(:case) == false
      assert OwnerPolicy.lock_mode_allowed?(:requirement_document) == false
    end

    test "ScopeTransfer preserves document_labels when attaching an independent document to a requirement",
         %{owner: owner} do
      {:ok, %{options: [label]}} =
        Properties.create_property(
          %{"name" => "Selection", "options" => [%{"value" => "Selected"}]},
          %{actor_id: owner.id, channel: "test"}
        )

      req = insert(:requirement, title: "Target Req")

      {:ok, native} =
        NativeDocuments.create(owner, %{
          "scope" => "native",
          "title" => "Transferable Doc",
          "markdown" => "Body text"
        })

      assert {:ok, _} = Labels.bind(:document, native.id, {:id, label.id})

      assert {:ok, attached} =
               ScopeTransfer.perform(native.id, owner, %{
                 "scope" => "native",
                 "scope_binding_id" => native.scope_binding_id,
                 "base_revision_id" => native.latest_revision.id,
                 "expected_requirement_id" => nil,
                 "expected_mode" => "direct",
                 "requirement_id" => req.id,
                 "kind" => "spec"
               })

      assert attached.requirement_id == req.id

      assert Repo.exists?(
               from dl in DocumentLabel,
                 where: dl.document_id == ^native.id and dl.label_id == ^label.id
             )
    end

    test "migration down guard refuses rollback when dedicated locked=true or working copies exist",
         %{owner: owner} do
      {doc, r1} = create_synthetic_dedicated_doc!(owner, "Guarded", "Body")

      {:ok, _} =
        run_in_tx(fn repo ->
          {:ok, d, h} = Scope.locked_any_head(repo, doc.id, :write)

          NativeDocuments.set_lock_locked(repo, d, h, owner, %{
            "base_revision_id" => r1.id,
            "locked" => true,
            "expected_locked" => false
          })
        end)

      guard_sql = """
      DO $$
      BEGIN
        IF EXISTS (SELECT 1 FROM documents WHERE NOT is_native AND locked = true)
           OR EXISTS (
             SELECT 1 FROM document_working_copies wc
             JOIN documents d ON d.id = wc.document_id
             WHERE NOT d.is_native
           )
           OR EXISTS (
             SELECT 1 FROM document_change_snapshots cs
             JOIN documents d ON d.id = cs.document_id
             WHERE NOT d.is_native
           )
           OR EXISTS (
             SELECT 1 FROM document_pending_resolutions pr
             JOIN documents d ON d.id = pr.document_id
             WHERE NOT d.is_native
           ) THEN
          RAISE EXCEPTION 'dedicated locking or working-copy state exists; preserve data and repair forward';
        END IF;
      END;
      $$;
      """

      assert_raise Postgrex.Error, ~r/dedicated locking or working-copy state exists/, fn ->
        Repo.query!(guard_sql)
      end
    end
  end

  describe "synthetic dedicated host H_proposal end-to-end publication kernel" do
    test "lock -> overlapping drafts -> 4-tuple proposals -> selective publish -> pending blocks unlock -> audited resolution -> unlock",
         %{owner: owner, author_a: author_a, author_b: author_b} do
      {doc, r1} = create_synthetic_dedicated_doc!(owner, "Design Draft", "Shared paragraph.")
      body_block = Enum.find(r1.blocks, &(&1.role == :body))
      events_before = Repo.aggregate(Receipt, :count)

      # 1. Lock dedicated document based on R1 (does not create a new revision)
      {:ok, locked_doc} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

          NativeDocuments.set_lock_locked(repo, d, head, owner, %{
            "base_revision_id" => r1.id,
            "locked" => true,
            "expected_locked" => false
          })
        end)

      assert locked_doc.locked == true
      assert locked_doc.latest_revision.id == r1.id
      assert Scope.effective_mode(locked_doc) == :manual

      # 2. Overlapping working copies from Author A and Author B on the same block
      {:ok, save_a} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

          NativeDocuments.write_content_locked(repo, d, head, author_a, %{
            "base_revision_id" => r1.id,
            "intent" => "proposal_only",
            "expected_mode" => "manual",
            "working_copy_id" => nil,
            "working_copy_version" => 0,
            "block_ops" => [
              %{
                "op" => "update",
                "block_id" => body_block.block_id,
                "content" => "Author A edit."
              }
            ]
          })
        end)

      {:ok, save_b} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

          NativeDocuments.write_content_locked(repo, d, head, author_b, %{
            "base_revision_id" => r1.id,
            "intent" => "proposal_only",
            "expected_mode" => "manual",
            "working_copy_id" => nil,
            "working_copy_version" => 0,
            "block_ops" => [
              %{
                "op" => "update",
                "block_id" => body_block.block_id,
                "content" => "Author B edit."
              }
            ]
          })
        end)

      assert save_a.outcome == :working_copy_saved
      assert save_b.outcome == :working_copy_saved

      # 3. Review proposals: scope is :dedicated (never :native) and conflicts are detected
      {:ok, review} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :read)
          NativeProposals.review_locked_document(repo, d, head)
        end)

      assert review.meta.scope == :dedicated
      assert review.meta.scope_binding_id == nil
      assert length(review.proposals) == 2

      prop_a = Enum.find(review.proposals, &(&1["actor_id"] == author_a.id))
      prop_b = Enum.find(review.proposals, &(&1["actor_id"] == author_b.id))
      assert prop_b["id"] in prop_a["conflicting_proposal_ids"]
      assert prop_a["id"] in prop_b["conflicting_proposal_ids"]

      # 4. Preview selecting only Author A
      commit_entry = %{
        "document_id" => doc.id,
        "base_revision_id" => r1.id,
        "expected_mode" => "manual",
        "proposal_ids" => [prop_a["id"]]
      }

      {:ok, preview} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :read)

          Publication.preview_locked_documents(repo, owner, %{doc.id => {d, head}}, [commit_entry])
        end)

      [doc_preview] = preview.previews
      assert doc_preview.after.markdown == "Author A edit."

      # Stale/tampered preview_match must be rejected
      bad_entry = Map.put(commit_entry, "expected_selection", doc_preview.expected_selection)

      assert {:error, :publication_preview_changed, %{}} =
               run_in_tx(fn repo ->
                 {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

                 Publication.publish_locked_documents(
                   repo,
                   owner,
                   %{doc.id => {d, head}},
                   [bad_entry],
                   "stale-preview-match"
                 )
               end)

      # 5. Publish Author A -> creates R2, rebases Author B into pending, emits no native/req event
      publish_entry = Map.put(commit_entry, "expected_selection", doc_preview.expected_selection)

      {:ok, published} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

          Publication.publish_locked_documents(
            repo,
            owner,
            %{doc.id => {d, head}},
            [publish_entry],
            preview.preview_match
          )
        end)

      [pub_receipt] = published.publications
      assert pub_receipt.scope == :dedicated
      assert pub_receipt.locked == true
      r2_id = pub_receipt.current_revision_id
      assert r2_id != r1.id
      assert Repo.aggregate(Receipt, :count) == events_before

      # 6. Author B now has 0 proposals and 1 pending conflict -> unlock MUST be refused
      {:ok, review_after} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :read)
          NativeProposals.review_locked_document(repo, d, head)
        end)

      assert review_after.meta.proposal_count == 0
      assert review_after.meta.pending_count == 1

      assert {:error, :unpublished_changes, details} =
               run_in_tx(fn repo ->
                 {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

                 NativeDocuments.set_lock_locked(repo, d, head, owner, %{
                   "base_revision_id" => r2_id,
                   "locked" => false,
                   "expected_locked" => true
                 })
               end)

      assert details.pending_count == 1

      # 7. Resolve pending via PendingResolutions kernel (with immutable audit record, nil scope_binding_id)
      {:ok, [b_copy]} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :read)
          RintoPMO.Documents.NativeDrafts.read(repo, d, head, {:copies, author_b.id}, owner)
        end)

      [pending_item] = b_copy.pending

      res_attrs = %{
        "action" => "preview",
        "decision" => "discard",
        "base_revision_id" => r2_id,
        "expected_mode" => "manual",
        "working_copy_id" => b_copy.id,
        "working_copy_version" => b_copy.version,
        "expected_source_actor_id" => author_b.id
      }

      {:ok, res_preview} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :read)
          PendingResolutions.preview_locked(repo, owner, d, head, pending_item["id"], res_attrs)
        end)

      confirm_attrs =
        res_attrs
        |> Map.put("action", "confirm")
        |> Map.put("preview_match", res_preview.preview_match)

      {:ok, confirmed} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

          PendingResolutions.confirm_locked(
            repo,
            owner,
            d,
            head,
            pending_item["id"],
            confirm_attrs
          )
        end)

      assert confirmed.resolution.outcome == :discarded
      assert confirmed.resolution.scope_binding_id == nil
      assert confirmed.remaining.pending_count == 0

      assert Repo.exists?(
               from pr in PendingResolution,
                 where: pr.document_id == ^doc.id and pr.pending_id == ^pending_item["id"]
             )

      {:ok, history} =
        run_in_tx(fn repo ->
          {:ok, d, _head} = Scope.locked_any_head(repo, doc.id, :read)
          PendingResolutions.list_locked(repo, owner, d, %{})
        end)

      assert length(history.data) == 1

      # 8. Now all drafts and pending items are clear -> unlock succeeds
      {:ok, unlocked} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

          NativeDocuments.set_lock_locked(repo, d, head, owner, %{
            "base_revision_id" => r2_id,
            "locked" => false,
            "expected_locked" => true
          })
        end)

      assert unlocked.locked == false
      assert Scope.effective_mode(unlocked) == :direct
    end

    test "author self-resolving pending on dedicated doc still records immutable audit", %{
      owner: owner,
      author_a: author_a,
      author_b: author_b
    } do
      {doc, r1} = create_synthetic_dedicated_doc!(owner, "Audit Draft", "Original block.")
      body_block = Enum.find(r1.blocks, &(&1.role == :body))

      {:ok, _} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

          NativeDocuments.set_lock_locked(repo, d, head, owner, %{
            "base_revision_id" => r1.id,
            "locked" => true,
            "expected_locked" => false
          })
        end)

      for {actor, text} <- [{author_a, "Version A"}, {author_b, "Version B"}] do
        {:ok, _} =
          run_in_tx(fn repo ->
            {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

            NativeDocuments.write_content_locked(repo, d, head, actor, %{
              "base_revision_id" => r1.id,
              "intent" => "proposal_only",
              "expected_mode" => "manual",
              "working_copy_id" => nil,
              "working_copy_version" => 0,
              "block_ops" => [
                %{"op" => "update", "block_id" => body_block.block_id, "content" => text}
              ]
            })
          end)
      end

      {:ok, review} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :read)
          NativeProposals.review_locked_document(repo, d, head)
        end)

      prop_a = Enum.find(review.proposals, &(&1["actor_id"] == author_a.id))

      entry = %{
        "document_id" => doc.id,
        "base_revision_id" => r1.id,
        "expected_mode" => "manual",
        "proposal_ids" => [prop_a["id"]]
      }

      {:ok, preview} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :read)
          Publication.preview_locked_documents(repo, owner, %{doc.id => {d, head}}, [entry])
        end)

      [dp] = preview.previews

      {:ok, %{publications: [%{current_revision_id: r2_id}]}} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

          Publication.publish_locked_documents(
            repo,
            owner,
            %{doc.id => {d, head}},
            [Map.put(entry, "expected_selection", dp.expected_selection)],
            preview.preview_match
          )
        end)

      {:ok, [b_copy]} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :read)
          RintoPMO.Documents.NativeDrafts.read(repo, d, head, {:own_copy, author_b.id}, author_b)
        end)

      [pending_item] = b_copy.pending

      # Author B resolves own pending via NativeDrafts.save -> MUST produce audit receipt
      {:ok, resolved} =
        run_in_tx(fn repo ->
          {:ok, d, head} = Scope.locked_any_head(repo, doc.id, :write)

          NativeDocuments.write_content_locked(repo, d, head, author_b, %{
            "base_revision_id" => r2_id,
            "intent" => "proposal_only",
            "expected_mode" => "manual",
            "working_copy_id" => b_copy.id,
            "working_copy_version" => b_copy.version,
            "resolve_pending_ids" => [pending_item["id"]]
          })
        end)

      assert [%{pending_id: pid, outcome: :saved_by_author, scope_binding_id: nil}] =
               resolved.pending_resolutions

      assert pid == pending_item["id"]
    end

    test "batch publish rolls back all dedicated documents when one entry fails", %{
      owner: owner,
      author_a: author_a
    } do
      {doc1, r1_1} = create_synthetic_dedicated_doc!(owner, "Doc 1", "Body 1")
      {doc2, r1_2} = create_synthetic_dedicated_doc!(owner, "Doc 2", "Body 2")
      b1 = Enum.find(r1_1.blocks, &(&1.role == :body))

      for {doc, head} <- [{doc1, r1_1}, {doc2, r1_2}] do
        {:ok, _} =
          run_in_tx(fn repo ->
            {:ok, d, h} = Scope.locked_any_head(repo, doc.id, :write)

            NativeDocuments.set_lock_locked(repo, d, h, owner, %{
              "base_revision_id" => head.id,
              "locked" => true,
              "expected_locked" => false
            })
          end)
      end

      {:ok, _} =
        run_in_tx(fn repo ->
          {:ok, d, h} = Scope.locked_any_head(repo, doc1.id, :write)

          NativeDocuments.write_content_locked(repo, d, h, author_a, %{
            "base_revision_id" => r1_1.id,
            "intent" => "proposal_only",
            "expected_mode" => "manual",
            "working_copy_id" => nil,
            "working_copy_version" => 0,
            "block_ops" => [%{"op" => "update", "block_id" => b1.block_id, "content" => "New 1"}]
          })
        end)

      {:ok, %{proposals: [prop1]}} =
        run_in_tx(fn repo ->
          {:ok, d, h} = Scope.locked_any_head(repo, doc1.id, :read)
          NativeProposals.review_locked_document(repo, d, h)
        end)

      entries = [
        %{
          "document_id" => doc1.id,
          "base_revision_id" => r1_1.id,
          "expected_mode" => "manual",
          "proposal_ids" => [prop1["id"]]
        },
        %{
          "document_id" => doc2.id,
          "base_revision_id" => r1_2.id,
          "expected_mode" => "manual",
          "proposal_ids" => [UUIDv7.generate()]
        }
      ]

      assert {:error, :proposal_expired, %{document_id: failed_id}} =
               run_in_tx(fn repo ->
                 targets =
                   [doc1.id, doc2.id]
                   |> Enum.sort()
                   |> Map.new(fn id ->
                     {:ok, d, h} = Scope.locked_any_head(repo, id, :write)
                     {id, {d, h}}
                   end)

                 Publication.publish_locked_documents(repo, owner, targets, entries, "any")
               end)

      assert failed_id == doc2.id

      # doc1 must still be at r1_1
      {:ok, head1} =
        run_in_tx(fn repo ->
          {:ok, _d, h} = Scope.locked_any_head(repo, doc1.id, :read)
          {:ok, h}
        end)

      assert head1.id == r1_1.id
    end
  end
end
