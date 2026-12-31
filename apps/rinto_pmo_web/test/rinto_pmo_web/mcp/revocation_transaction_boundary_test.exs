defmodule RintoPMOWeb.MCP.RevocationTransactionBoundaryTest do
  @moduledoc """
  Unboxed multi-connection proofs for true Postgres transaction boundaries:
  1. DraftBook directory (`draft_book-list_documents` & `rinto://draft_book/{id}`)
     runs inside a real `REPEATABLE READ READ ONLY` snapshot (no Sandbox fallback),
     cannot observe a concurrent revocation committed on another connection inside
     the snapshot, and refuses delivery via the independent post-snapshot recheck.
  2. `document-show` (`:extended`) and `rinto://document/{id}` (`:standard`)
     recheck their exact entrypoint key outside `read_document_tx` after an
     independent connection drops only the entrypoint key.
  3. `Cases.Content.register` (first write & replay) and `Cases.Content.update`
     (`changed: true` & `changed: false`) hold `FOR SHARE` on `mcp_credentials`
     so a concurrent revoker on another connection is demonstrably blocked
     (`pg_blocking_pids`) until outermost `COMMIT`; revocation then commits
     before post-commit `Authority.read`, returning `committed` only on real
     mutations and `forbidden` on replay / no-op.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias FastestMCP.Tools.Result
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Cases.{Access, Case, Content, Deletion}

  alias RintoPMO.Documents.{
    Document,
    DocumentLabel,
    DocumentRevision,
    NativeDocuments,
    RevisionEvent
  }

  alias RintoPMO.Knowledge.Labels
  alias RintoPMO.{MCPCredentials, Properties, Repo, Reviews}
  alias RintoPMO.MCPCredentials.{Credential, Grants}
  alias RintoPMO.Reviews.DraftBook

  alias RintoPMOWeb.MCP.{
    Capabilities,
    DocumentEditTools,
    ResourceDetails,
    Servers
  }

  setup do
    Mox.stub_with(RintoPMO.DocumentsMock, RintoPMO.Documents)
    :ok
  end

  test "draft_book-list_documents and rinto://draft_book/{id} refuse after independent connection revokes during real REPEATABLE READ READ ONLY snapshot" do
    with_cleanups(fn add_sentinel_cleanup ->
      sentinels = seed_sentinels!(add_sentinel_cleanup)

      with_cleanups(fn add_cleanup ->
        Sandbox.unboxed_run(Repo, fn ->
          %{owner: owner, agent: agent, label: label} = seed_actors_and_label!(add_cleanup)
          server = Servers.All.server([])

          {:ok, book} = Reviews.create_review(%{title: "Snapshot Boundary Book"})

          add_cleanup.(fn ->
            cleanup_entity_bus_and_jobs!([book.id])
            Repo.query!("DELETE FROM reviews WHERE id = $1", [Ecto.UUID.dump!(book.id)])
          end)

          web = {:web, owner.id, RintoPMO.Actors.actor_token_generation()}
          {:ok, item} = DraftBook.create(web, book.id, %{"title" => "Draft 1", "markdown" => "B"})

          add_cleanup.(fn ->
            cleanup_entity_bus_and_jobs!([item.id, item.document_id])
            raw_item = Ecto.UUID.dump!(item.id)
            Repo.delete_all(from(dl in DocumentLabel, where: dl.document_id == ^item.document_id))

            Repo.query!("DELETE FROM review_document_revisions WHERE document_id = $1", [
              raw_item
            ])

            Repo.query!("DELETE FROM review_documents WHERE id = $1", [raw_item])
            cleanup_doc!(item.document_id)
          end)

          {:ok, _} = Labels.bind_document(web, item.document_id, label.id)

          # 1. draft_book-list_documents
          cred_dir =
            issue_cred!(owner, agent, [
              "tool:draft_book-list_documents",
              "tool:document-get_labels"
            ])

          ctx_dir = mcp_ctx(agent, cred_dir, server)
          list_tool = Enum.find(server.tools, &(&1.name == "draft_book-list_documents"))

          result =
            with_snapshot_revocation(
              cred_dir.id,
              ["tool:draft_book-list_documents"],
              fn ->
                list_tool.compiled.(
                  %{"draft_book_id" => book.id, "include_labels" => true},
                  ctx_dir
                )
              end
            )

          assert %Result{is_error: true, content: msg} = result
          assert msg =~ "forbidden"

          # 2. rinto://draft_book/{id}
          cred_tpl =
            issue_cred!(owner, agent, [
              "resource_template:rinto://draft_book/{id}",
              "tool:document-get_labels"
            ])

          ctx_tpl = mcp_ctx(agent, cred_tpl, server)

          assert {:error, :forbidden} ==
                   with_snapshot_revocation(
                     cred_tpl.id,
                     ["resource_template:rinto://draft_book/{id}"],
                     fn -> ResourceDetails.read("draft_book", book.id, nil, %{}, ctx_tpl) end
                   )
        end)
      end)

      assert_sentinels_intact!(sentinels)
    end)
  end

  test "document-show (:extended) and rinto://document/{id} (:standard) refuse after independent connection drops only entrypoint key mid-tx" do
    with_cleanups(fn add_sentinel_cleanup ->
      sentinels = seed_sentinels!(add_sentinel_cleanup)

      with_cleanups(fn add_cleanup ->
        Sandbox.unboxed_run(Repo, fn ->
          %{owner: owner, agent: agent, label: label} = seed_actors_and_label!(add_cleanup)
          server = Servers.All.server([])
          web = {:web, owner.id, RintoPMO.Actors.actor_token_generation()}

          {:ok, active_doc} =
            NativeDocuments.create(owner, %{
              "scope" => "native",
              "title" => "Active Doc",
              "markdown" => "Body A"
            })

          add_cleanup.(fn ->
            cleanup_entity_bus_and_jobs!([active_doc.id])
            cleanup_doc!(active_doc.id)
          end)

          {:ok, archived_doc} =
            NativeDocuments.create(owner, %{
              "scope" => "native",
              "title" => "Archived Doc",
              "markdown" => "Body B"
            })

          add_cleanup.(fn ->
            cleanup_entity_bus_and_jobs!([archived_doc.id])
            cleanup_doc!(archived_doc.id)
          end)

          {:ok, _} = Labels.bind_document(web, active_doc.id, label.id)
          {:ok, _} = Labels.bind_document(web, archived_doc.id, label.id)
          {:ok, _} = RintoPMO.Documents.archive_document(Repo.get!(Document, archived_doc.id))

          # 1. document-show on archived doc (:extended) — drop ONLY tool:document-show
          cred_show =
            issue_cred!(owner, agent, ["tool:document-show", "tool:document-get_labels"])

          res_show =
            with_independent_tx_update(
              ~r/"document_labels"/i,
              cred_show.id,
              ["tool:document-get_labels"],
              fn ->
                DocumentEditTools.show(
                  %{"document_id" => archived_doc.id},
                  mcp_ctx(agent, cred_show, server)
                )
              end
            )

          assert %Result{is_error: true, content: msg} = res_show
          assert msg =~ "forbidden"

          # 2. rinto://document/{id} on active doc (:standard) — drop ONLY resource_template
          cred_tpl =
            issue_cred!(owner, agent, [
              "resource_template:rinto://document/{id}",
              "tool:document-get_labels"
            ])

          assert {:error, :forbidden} ==
                   with_independent_tx_update(
                     ~r/"document_labels"/i,
                     cred_tpl.id,
                     ["tool:document-get_labels"],
                     fn ->
                       ResourceDetails.read(
                         "document",
                         active_doc.id,
                         nil,
                         %{},
                         mcp_ctx(agent, cred_tpl, server)
                       )
                     end
                   )
        end)
      end)

      assert_sentinels_intact!(sentinels)
    end)
  end

  test "Cases.Content.register/update revoker blocks on FOR SHARE until outermost COMMIT, then post-commit recheck returns committed vs forbidden" do
    with_cleanups(fn add_sentinel_cleanup ->
      sentinels = seed_sentinels!(add_sentinel_cleanup)

      with_cleanups(fn add_cleanup ->
        Sandbox.unboxed_run(Repo, fn ->
          %{owner: owner, agent: agent} = seed_actors_and_label!(add_cleanup)
          server = Servers.All.server([])
          catalog = Capabilities.catalog(server)
          published = MapSet.new(catalog.tools ++ catalog.resource_templates, & &1.key)
          rid = UUIDv7.generate()
          reg_payload = %{"request_id" => rid, "title" => "Boundary Case", "markdown" => "Body"}

          add_cleanup.(fn ->
            cleanup_registered_cases!(owner, agent.id, rid)
          end)

          # 1. First Content.register (changed): revoker blocks on FOR SHARE until COMMIT -> committed
          cred1 = issue_cred!(owner, agent, ["tool:case-register"])
          acc1 = Access.mcp(agent, ["tool:case-register"], {:mcp, agent.id, cred1.id, published})

          assert {:ok, %{result: "committed"}} ==
                   with_post_commit_revocation(
                     ~r/"cases"/i,
                     cred1.id,
                     owner.id,
                     fn -> Content.register(acc1, reg_payload) end
                   )

          %{"id" => case_id} =
            Repo.one!(
              from(r in "knowledge_requests",
                where:
                  r.operation == "case_document_register" and r.scope == ^agent.id and
                    r.request_id == ^rid,
                select: r.result
              )
            )

          live_case = Repo.get!(Case, case_id)

          # 2. Replay Content.register (unchanged): revoker blocks until COMMIT -> forbidden
          cred2 = issue_cred!(owner, agent, ["tool:case-register"])
          acc2 = Access.mcp(agent, ["tool:case-register"], {:mcp, agent.id, cred2.id, published})

          assert {:error, :forbidden} ==
                   with_post_commit_revocation(
                     ~r/"knowledge_requests"/i,
                     cred2.id,
                     owner.id,
                     fn -> Content.register(acc2, reg_payload) end
                   )

          # 3. Content.update (changed: true): revoker blocks until COMMIT -> committed
          {:ok, head1} = Content.head(live_case.document_id)
          cred3 = issue_cred!(owner, agent, ["tool:case-update"])
          acc3 = Access.mcp(agent, ["tool:case-update"], {:mcp, agent.id, cred3.id, published})

          assert {:ok, %{result: "committed"}} ==
                   with_post_commit_revocation(
                     ~r/"cases"/i,
                     cred3.id,
                     owner.id,
                     fn ->
                       Content.update(acc3, live_case.id, %{
                         "base_revision_id" => head1.id,
                         "title" => "Boundary Case v2"
                       })
                     end
                   )

          {:ok, head2} = Content.head(live_case.document_id)
          assert head2.id != head1.id

          # 4. Content.update (changed: false): revoker blocks until COMMIT -> forbidden
          cred4 = issue_cred!(owner, agent, ["tool:case-update"])
          acc4 = Access.mcp(agent, ["tool:case-update"], {:mcp, agent.id, cred4.id, published})

          assert {:error, :forbidden} ==
                   with_post_commit_revocation(
                     ~r/"cases"/i,
                     cred4.id,
                     owner.id,
                     fn ->
                       Content.update(acc4, live_case.id, %{
                         "base_revision_id" => head2.id,
                         "title" => "Boundary Case v2"
                       })
                     end
                   )
        end)
      end)

      assert_sentinels_intact!(sentinels)
    end)
  end

  defp with_cleanups(fun) do
    key = {:rinto81_cleanups, make_ref()}
    Process.put(key, [])

    add_cleanup = fn cleanup ->
      Process.put(key, [cleanup | Process.get(key, [])])
    end

    try do
      fun.(add_cleanup)
    after
      cleanups = Process.delete(key) || []

      Sandbox.unboxed_run(Repo, fn ->
        Enum.each(cleanups, & &1.())
      end)
    end
  end

  # Runs `fun` on the current unboxed connection; when `document_labels` is read inside
  # `REPEATABLE READ READ ONLY`, commits a credential downgrade on a SECOND Postgres
  # connection, proves the active snapshot STILL sees the old grant, and lets the
  # post-snapshot recheck outside the transaction observe the revocation.
  defp with_snapshot_revocation(cred_id, new_keys, fun) do
    owner_pid = self()
    id = "rinto81-snap-rev-#{System.unique_integer([:positive])}"
    fired = :atomics.new(1, [])

    handler = fn _event, _meas, %{query: query}, _cfg ->
      if matching_query?(owner_pid, query, ~r/"document_labels"/i, fired, 0, 1) do
        revoke_inside_repeatable_read_snapshot!(cred_id, new_keys)
      end
    end

    with_query_telemetry(id, handler, fn ->
      result = fun.()
      assert :atomics.get(fired, 1) == 1
      result
    end)
  end

  defp revoke_inside_repeatable_read_snapshot!(cred_id, new_keys) do
    assert Repo.in_transaction?()

    assert %{rows: [["repeatable read", "on"]]} =
             Repo.query!(
               "SELECT current_setting('transaction_isolation'), current_setting('transaction_read_only')"
             )

    update_cred_keys_on_separate_conn!(cred_id, new_keys)

    # Prove the active REPEATABLE READ snapshot STILL sees the pre-revocation grant
    in_snap_keys =
      Repo.one!(from(c in Credential, where: c.id == ^cred_id, select: c.capability_keys))

    assert "tool:document-get_labels" in in_snap_keys
  end

  defp with_independent_tx_update(pattern, cred_id, new_keys, fun) do
    owner_pid = self()
    id = "rinto81-tx-upd-#{System.unique_integer([:positive])}"
    fired = :atomics.new(1, [])

    handler = fn _event, _meas, %{query: query}, _cfg ->
      if matching_query?(owner_pid, query, pattern, fired, 0, 1) do
        assert Repo.in_transaction?()
        update_cred_keys_on_separate_conn!(cred_id, new_keys)
      end
    end

    with_query_telemetry(id, handler, fn ->
      result = fun.()
      assert :atomics.get(fired, 1) == 1
      result
    end)
  end

  defp update_cred_keys_on_separate_conn!(cred_id, new_keys) do
    revoker =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.update_all(
            from(c in Credential, where: c.id == ^cred_id),
            set: [capability_keys: new_keys]
          )

          :updated
        end)
      end)

    assert :updated == Task.await(revoker, 5_000)
  end

  # Proves mathematically that revocation cannot commit inside Authority.write's transaction:
  # 1. Inside the write tx, Connection B starts UPDATE mcp_credentials and blocks on
  #    Connection A's FOR SHARE lock (proven via pg_blocking_pids).
  # 2. On Connection A's outermost COMMIT (after tx commits, before post-commit Authority.read),
  #    Connection A awaits Connection B's commit so Authority.read observes the revocation.
  defp with_post_commit_revocation(tx_pattern, cred_id, revoker_actor_id, fun) do
    owner_pid = self()
    %{rows: [[writer_pg_pid]]} = Repo.query!("SELECT pg_backend_pid()")
    id = "rinto81-post-commit-#{System.unique_integer([:positive])}"
    phase = :atomics.new(1, [])
    key = {:rinto81_revoker_task, id}

    ctx = %{
      owner_pid: owner_pid,
      writer_pg_pid: writer_pg_pid,
      tx_pattern: tx_pattern,
      cred_id: cred_id,
      revoker_actor_id: revoker_actor_id,
      phase: phase,
      key: key
    }

    handler = fn _event, _meas, %{query: query}, _cfg ->
      handle_post_commit_query(query, ctx)
    end

    try do
      with_query_telemetry(id, handler, fn ->
        result = fun.()
        assert :atomics.get(phase, 1) == 2
        result
      end)
    after
      case Process.delete(key) do
        %Task{} = task -> Task.shutdown(task, :brutal_kill)
        _ -> :ok
      end
    end
  end

  defp handle_post_commit_query(query, ctx) do
    cond do
      matching_query?(ctx.owner_pid, query, ctx.tx_pattern, ctx.phase, 0, 1) ->
        start_blocked_revoker!(ctx)

      commit_query?(ctx.owner_pid, query, ctx.phase) ->
        revoker = Process.delete(ctx.key)
        assert :revoked == Task.await(revoker, 5_000)

      true ->
        :ok
    end
  end

  defp start_blocked_revoker!(ctx) do
    assert Repo.in_transaction?()
    parent = self()

    revoker =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          %{rows: [[revoker_pg_pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:revoker_pg_pid, revoker_pg_pid})

          Repo.update_all(
            from(c in Credential, where: c.id == ^ctx.cred_id),
            set: [
              digest: nil,
              revoked_at: DateTime.utc_now(),
              revoked_by_id: ctx.revoker_actor_id
            ]
          )

          :revoked
        end)
      end)

    revoker_pg_pid =
      receive do
        {:revoker_pg_pid, pid} -> pid
      after
        5_000 -> raise "timed out waiting for revoker pg pid"
      end

    Process.put(ctx.key, revoker)

    # Prove Connection B is blocked specifically on Connection A's FOR SHARE lock
    assert wait_blocked_on_separate_conn?(
             revoker_pg_pid,
             ctx.writer_pg_pid,
             System.monotonic_time(:millisecond) + 3_000
           )
  end

  defp matching_query?(owner_pid, query, pattern, atomic, from_val, to_val) do
    self() == owner_pid and is_binary(query) and Regex.match?(pattern, query) and
      :atomics.compare_exchange(atomic, 1, from_val, to_val) == :ok
  end

  defp commit_query?(owner_pid, query, phase) do
    self() == owner_pid and is_binary(query) and String.downcase(query) == "commit" and
      :atomics.compare_exchange(phase, 1, 1, 2) == :ok
  end

  defp with_query_telemetry(id, handler, fun) do
    :ok = :telemetry.attach(id, [:rinto_pmo, :repo, :query], handler, nil)

    try do
      fun.()
    after
      :telemetry.detach(id)
    end
  end

  defp wait_blocked_on_separate_conn?(waiter_pg_pid, holder_pg_pid, until) do
    checker =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          poll_blocked(waiter_pg_pid, holder_pg_pid, until)
        end)
      end)

    Task.await(checker, 5_000)
  end

  defp poll_blocked(waiter_pg_pid, holder_pg_pid, until) do
    case Repo.query!("SELECT pg_blocking_pids($1::int)", [waiter_pg_pid]) do
      %{rows: [[pids]]} when is_list(pids) ->
        if holder_pg_pid in pids do
          true
        else
          System.monotonic_time(:millisecond) < until and
            (Process.sleep(10) && poll_blocked(waiter_pg_pid, holder_pg_pid, until))
        end

      _ ->
        System.monotonic_time(:millisecond) < until and
          (Process.sleep(10) && poll_blocked(waiter_pg_pid, holder_pg_pid, until))
    end
  end

  defp mcp_ctx(agent, cred, server) do
    %{auth: %{actor_id: agent.id, credential_id: cred.id}, server: server}
  end

  defp seed_actors_and_label!(add_cleanup) do
    owner =
      Repo.insert!(%Actor{
        name: "BoundOwner-#{System.unique_integer([:positive])}",
        kind: :human,
        source: :human,
        enabled: true
      })

    add_cleanup.(fn ->
      Repo.delete_all(from(a in Actor, where: a.id == ^owner.id))
    end)

    agent =
      Repo.insert!(%Actor{
        name: "BoundAgent-#{System.unique_integer([:positive])}",
        kind: :agent,
        source: :multica,
        enabled: true
      })

    add_cleanup.(fn ->
      raw_agent = Ecto.UUID.dump!(agent.id)

      Repo.query!(
        "DELETE FROM mcp_grant_changes WHERE credential_id IN (SELECT id FROM mcp_credentials WHERE actor_id = $1)",
        [raw_agent]
      )

      Repo.delete_all(from(c in Credential, where: c.actor_id == ^agent.id))
      Repo.delete_all(from(a in Actor, where: a.id == ^agent.id))
    end)

    {:ok, %{id: prop_id, options: [label]}} =
      Properties.create_property(
        %{
          "name" => "BoundTag-#{System.unique_integer([:positive])}",
          "options" => [%{"value" => "bound"}]
        },
        %{actor_id: owner.id, channel: "test"}
      )

    add_cleanup.(fn ->
      raw_prop = Ecto.UUID.dump!(prop_id)
      Repo.query!("DELETE FROM labels WHERE property_id = $1", [raw_prop])
      Repo.query!("DELETE FROM properties WHERE id = $1", [raw_prop])
    end)

    %{owner: owner, agent: agent, label: label}
  end

  defp issue_cred!(owner, agent, keys) do
    entries =
      Enum.map(keys, fn k ->
        [kind, name] = String.split(k, ":", parts: 2)
        %{key: k, kind: kind, name: name, description: k, aliases: []}
      end)

    catalog = Grants.catalog(entries)

    {:ok, cred, _token} =
      MCPCredentials.issue(
        owner,
        %{intent: "issue", actor_id: agent.id, legacy: true, capability_keys: keys},
        catalog
      )

    cred
  end

  defp cleanup_doc!(doc_id) do
    rev_ids = Repo.all(from(r in DocumentRevision, where: r.document_id == ^doc_id, select: r.id))

    if rev_ids != [] do
      Repo.delete_all(
        from(j in Oban.Job,
          where:
            j.worker == "RintoPMO.Documents.ChunkIndexWorker" and
              fragment("?->>'revision_id' = ANY(?)", j.args, ^rev_ids)
        )
      )
    end

    Repo.delete_all(from(dl in DocumentLabel, where: dl.document_id == ^doc_id))
    Repo.delete_all(from(re in RevisionEvent, where: re.document_id == ^doc_id))
    Repo.delete_all(from(d in Document, where: d.id == ^doc_id))
  end

  defp cleanup_registered_cases!(owner, agent_id, rid) do
    responses =
      Repo.all(
        from(r in "knowledge_requests",
          where:
            r.operation == "case_document_register" and r.scope == ^agent_id and
              r.request_id == ^rid,
          select: r.result
        )
      )

    for %{"id" => case_id} <- responses do
      doc_id =
        case Repo.get(Case, case_id) do
          %Case{document_id: id} ->
            web_access = Access.web(owner)
            {:ok, %{impact_version: ver}} = Deletion.impact(web_access, case_id, %{})
            {:ok, :deleted} = Deletion.delete(web_access, case_id, ver)
            id

          nil ->
            nil
        end

      cleanup_entity_bus_and_jobs!(Enum.reject([case_id, doc_id], &is_nil/1))
      if doc_id, do: cleanup_doc!(doc_id)
    end

    Repo.delete_all(
      from(r in "knowledge_requests",
        where:
          r.operation == "case_document_register" and r.scope == ^agent_id and
            r.request_id == ^rid
      )
    )
  end

  defp cleanup_entity_bus_and_jobs!(entity_ids) do
    patterns = Enum.map(entity_ids, &"%#{&1}%")

    receipt_rows =
      Repo.all(
        from(r in "bus_receipts",
          where: fragment("?::text LIKE ANY(?)", r.payload, ^patterns),
          select: {r.id, r.job_id}
        )
      )

    receipt_ids = Enum.map(receipt_rows, &elem(&1, 0))
    job_ids = receipt_rows |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1)

    if receipt_ids != [] do
      receipt_strings = Enum.map(receipt_ids, &Ecto.UUID.load!/1)

      Repo.delete_all(
        from(j in Oban.Job,
          where:
            j.worker == "RintoPMO.EventBus.ProcessEvent" and
              fragment("?->>'receipt_id' = ANY(?)", j.args, ^receipt_strings)
        )
      )

      if job_ids != [] do
        Repo.delete_all(from(j in Oban.Job, where: j.id in ^job_ids))
      end

      instance_ids =
        Repo.all(from(i in "bus_instances", where: i.receipt_id in ^receipt_ids, select: i.id))

      if instance_ids != [] do
        Repo.delete_all(from(c in "bus_approval_cards", where: c.instance_id in ^instance_ids))
        Repo.delete_all(from(d in "bus_deliveries", where: d.instance_id in ^instance_ids))
        Repo.delete_all(from(i in "bus_instances", where: i.id in ^instance_ids))
      end

      Repo.delete_all(from(r in "bus_receipts", where: r.id in ^receipt_ids))
    end
  end

  defp seed_sentinels!(add_cleanup) do
    Sandbox.unboxed_run(Repo, fn ->
      doc = Repo.insert!(%Document{Document.new_dedicated() | locked: true})

      add_cleanup.(fn ->
        Repo.delete_all(from(d in Document, where: d.id == ^doc.id))
      end)

      job =
        Repo.insert!(%Oban.Job{
          worker: "RintoPMO.SentinelWorker",
          queue: "default",
          state: "available",
          args: %{"sentinel" => doc.id}
        })

      add_cleanup.(fn ->
        Repo.delete_all(from(j in Oban.Job, where: j.id == ^job.id))
      end)

      receipt_id = UUIDv7.generate()
      raw_receipt = Ecto.UUID.dump!(receipt_id)

      Repo.query!(
        """
        INSERT INTO bus_receipts (id, source, event_id, type, payload, digest, accepted_at, failed)
        VALUES ($1, 'pmo', $2, 'sentinel.event', $3, $4, NOW(), false)
        """,
        [raw_receipt, "sentinel-#{receipt_id}", %{"sentinel_doc_id" => doc.id}, <<1, 2, 3>>]
      )

      add_cleanup.(fn ->
        Repo.delete_all(from(r in "bus_receipts", where: r.id == ^raw_receipt))
      end)

      %{doc_id: doc.id, job_id: job.id, receipt_id: receipt_id}
    end)
  end

  defp assert_sentinels_intact!(%{doc_id: doc_id, job_id: job_id, receipt_id: receipt_id}) do
    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.get!(Document, doc_id).locked == true
      assert Repo.get!(Oban.Job, job_id) != nil

      assert Repo.exists?(from(r in "bus_receipts", where: r.id == ^Ecto.UUID.dump!(receipt_id)))
    end)
  end
end
