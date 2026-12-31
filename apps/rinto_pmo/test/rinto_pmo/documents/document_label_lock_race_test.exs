defmodule RintoPMO.Documents.DocumentLabelLockRaceTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Actors.Actor

  alias RintoPMO.Documents.{
    Document,
    DocumentLabel,
    DocumentRevision,
    NativeDocuments,
    RevisionEvent
  }

  alias RintoPMO.Knowledge.Labels
  alias RintoPMO.{MCPCredentials, Properties, Repo, Requirements, Reviews}
  alias RintoPMO.MCPCredentials.{Credential, Grants}
  alias RintoPMO.Reviews.{DraftBook, Review}

  test "transfer from native to requirement_document while writer is blocked on document FOR UPDATE lock refuses bind and leaves sentinels intact" do
    with_cleanups(fn add_sentinel_cleanup ->
      sentinels = seed_sentinels!(add_sentinel_cleanup)

      with_cleanups(fn add_cleanup ->
        Sandbox.unboxed_run(Repo, fn ->
          %{owner: owner, agent: agent, label: label} = seed_actors_and_label!(add_cleanup)
          web = {:web, owner.id, RintoPMO.Actors.actor_token_generation()}

          # Create req before doc so LIFO always deletes doc (which may reference req.id
          # after transfer) before deleting req.
          {:ok, {req, _}} =
            Requirements.create_requirement(web, %{"title" => "Transfer Target Req"})

          add_cleanup.(fn ->
            cleanup_entity_bus_and_jobs!([req.id, req.document_id])
            raw_req = Ecto.UUID.dump!(req.id)

            Repo.query!("DELETE FROM requirement_status_entries WHERE requirement_id = $1", [
              raw_req
            ])

            Repo.delete_all(from(r in Requirements.Requirement, where: r.id == ^req.id))
            cleanup_doc!(req.document_id)
          end)

          {:ok, doc} =
            NativeDocuments.create(owner, %{
              "scope" => "native",
              "title" => "Transfer Race Doc",
              "markdown" => "Initial"
            })

          add_cleanup.(fn ->
            cleanup_entity_bus_and_jobs!([doc.id])
            cleanup_doc!(doc.id)
          end)

          caller = issue_cred!(owner, agent, ["tool:document-bind_label"])
          parent = self()

          holder =
            Task.async(fn ->
              Sandbox.unboxed_run(Repo, fn ->
                Repo.transact(fn repo ->
                  %{rows: [[holder_pid]]} = repo.query!("SELECT pg_backend_pid()")

                  locked =
                    repo.one!(from(d in Document, where: d.id == ^doc.id, lock: "FOR UPDATE"))

                  send(parent, {:doc_locked, holder_pid})

                  receive do
                    :commit_transfer -> :ok
                  after
                    5_000 -> raise "timed out waiting to commit transfer"
                  end

                  repo.update!(
                    Ecto.Changeset.change(locked,
                      requirement_id: req.id,
                      status: :draft,
                      kind: :general,
                      locked: nil
                    )
                  )

                  {:ok, :transferred}
                end)
              end)
            end)

          assert_receive {:doc_locked, holder_pid}, 5_000

          waiter =
            Task.async(fn ->
              Sandbox.unboxed_run(Repo, fn ->
                %{rows: [[waiter_pid]]} = Repo.query!("SELECT pg_backend_pid()")
                send(parent, {:waiter, waiter_pid})
                Labels.bind_document(caller, doc.id, label.id, error_mode: :mcp)
              end)
            end)

          assert_receive {:waiter, waiter_pid}, 5_000

          try do
            assert blocked_by?(
                     waiter_pid,
                     holder_pid,
                     System.monotonic_time(:millisecond) + 3_000
                   )
          after
            send(holder.pid, :commit_transfer)
          end

          assert {:ok, :transferred} = Task.await(holder, 5_000)
          assert {:error, :not_found} = Task.await(waiter, 5_000)
          assert Labels.list_document_labels(Repo, doc.id) == []
        end)
      end)

      assert_sentinels_intact!(sentinels)
    end)
  end

  test "archiving a DraftBook while writer is blocked on parent Review FOR UPDATE lock refuses bind with review_archived and leaves sentinels intact" do
    with_cleanups(fn add_sentinel_cleanup ->
      sentinels = seed_sentinels!(add_sentinel_cleanup)

      with_cleanups(fn add_cleanup ->
        Sandbox.unboxed_run(Repo, fn ->
          %{owner: owner, agent: agent, label: label} = seed_actors_and_label!(add_cleanup)
          {:ok, book} = Reviews.create_review(%{title: "Archive Race Book"})

          add_cleanup.(fn ->
            cleanup_entity_bus_and_jobs!([book.id])
            Repo.query!("DELETE FROM reviews WHERE id = $1", [Ecto.UUID.dump!(book.id)])
          end)

          web = {:web, owner.id, RintoPMO.Actors.actor_token_generation()}
          {:ok, item} = DraftBook.create(web, book.id, %{"title" => "Item", "markdown" => "Body"})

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

          caller =
            issue_cred!(owner, agent, [
              "tool:draft_book-show_document",
              "tool:document-bind_label",
              "permission:draft_book-document_label_bind"
            ])

          parent = self()

          holder =
            Task.async(fn ->
              Sandbox.unboxed_run(Repo, fn ->
                Repo.transact(fn repo ->
                  %{rows: [[holder_pid]]} = repo.query!("SELECT pg_backend_pid()")

                  locked =
                    repo.one!(from(r in Review, where: r.id == ^book.id, lock: "FOR UPDATE"))

                  send(parent, {:book_locked, holder_pid})

                  receive do
                    :commit_archive -> :ok
                  after
                    5_000 -> raise "timed out waiting to archive book"
                  end

                  repo.update!(Ecto.Changeset.change(locked, archived_at: DateTime.utc_now()))
                  {:ok, :archived}
                end)
              end)
            end)

          assert_receive {:book_locked, holder_pid}, 5_000

          waiter =
            Task.async(fn ->
              Sandbox.unboxed_run(Repo, fn ->
                %{rows: [[waiter_pid]]} = Repo.query!("SELECT pg_backend_pid()")
                send(parent, {:waiter, waiter_pid})
                Labels.bind_document(caller, item.document_id, label.id, error_mode: :mcp)
              end)
            end)

          assert_receive {:waiter, waiter_pid}, 5_000

          try do
            assert blocked_by?(
                     waiter_pid,
                     holder_pid,
                     System.monotonic_time(:millisecond) + 3_000
                   )
          after
            send(holder.pid, :commit_archive)
          end

          assert {:ok, :archived} = Task.await(holder, 5_000)
          assert {:error, :review_archived} = Task.await(waiter, 5_000)
          assert Labels.list_document_labels(Repo, item.document_id) == []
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

  defp blocked_by?(waiter_pid, holder_pid, until) do
    case Repo.query!("SELECT pg_blocking_pids($1::int)", [waiter_pid]) do
      %{rows: [[pids]]} when is_list(pids) ->
        if holder_pid in pids do
          true
        else
          System.monotonic_time(:millisecond) < until and
            (Process.sleep(10) && blocked_by?(waiter_pid, holder_pid, until))
        end

      _ ->
        System.monotonic_time(:millisecond) < until and
          (Process.sleep(10) && blocked_by?(waiter_pid, holder_pid, until))
    end
  end

  defp seed_actors_and_label!(add_cleanup) do
    owner =
      Repo.insert!(%Actor{
        name: "RaceOwner-#{System.unique_integer([:positive])}",
        kind: :human,
        source: :human,
        enabled: true
      })

    add_cleanup.(fn ->
      Repo.delete_all(from(a in Actor, where: a.id == ^owner.id))
    end)

    agent =
      Repo.insert!(%Actor{
        name: "RaceAgent-#{System.unique_integer([:positive])}",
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
          "name" => "LockRaceTag-#{System.unique_integer([:positive])}",
          "options" => [%{"value" => "race"}]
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
        %{
          intent: "issue",
          actor_id: agent.id,
          legacy: true,
          capability_keys: keys
        },
        catalog
      )

    {:mcp, agent.id, cred.id, MapSet.new(keys)}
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
