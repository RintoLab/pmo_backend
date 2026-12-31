defmodule RintoPMO.Documents.DedicatedLockMigrationDownTest.IsolatedRepo do
  use Ecto.Repo,
    otp_app: :rinto_pmo,
    adapter: Ecto.Adapters.Postgres
end

defmodule RintoPMO.Documents.DedicatedLockMigrationDownTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.Postgres
  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Actors.Actor

  alias RintoPMO.Documents.{
    ChangeSnapshot,
    Document,
    DocumentRevision,
    PendingResolution,
    WorkingCopy
  }

  alias RintoPMO.Documents.DedicatedLockMigrationDownTest.IsolatedRepo
  alias RintoPMO.Repo

  @migration_version 20_261_231_113_025
  @migration_mod RintoPMO.Repo.Migrations.AllowDedicatedDocumentLocking
  @migrations_dir Path.expand("../../../priv/repo/migrations", __DIR__)

  test "real migration down/0 refuses each of the 4 guarded states independently in an exclusive DB without touching the regular test DB" do
    with_cleanups(fn add_sentinel_cleanup ->
      sentinels = seed_sentinels!(add_sentinel_cleanup)

      with_isolated_db(fn ->
        actor =
          IsolatedRepo.insert!(%Actor{
            name: "MigOwner-#{System.unique_integer([:positive])}",
            kind: :human,
            source: :human,
            enabled: true
          })

        {doc, rev} = create_dedicated_doc!(actor)

        # 1. ONLY locked = true blocks rollback
        IsolatedRepo.update_all(from(d in Document, where: d.id == ^doc.id), set: [locked: true])
        assert_down_refused!()
        assert IsolatedRepo.get!(Document, doc.id).locked == true
        IsolatedRepo.update_all(from(d in Document, where: d.id == ^doc.id), set: [locked: false])

        # 2. ONLY document_working_copies blocks rollback
        wc =
          IsolatedRepo.insert!(%WorkingCopy{
            document_id: doc.id,
            base_revision_id: rev.id,
            actor_id: actor.id,
            version: 1,
            body: %{"title" => "WC", "blocks" => []},
            pending: []
          })

        assert_down_refused!()
        IsolatedRepo.delete!(wc)

        # 3. ONLY document_change_snapshots blocks rollback
        cs =
          IsolatedRepo.insert!(%ChangeSnapshot{
            document_id: doc.id,
            base_revision_id: rev.id,
            actor_id: actor.id,
            change: %{"operation" => "title", "after" => "New"},
            computed_at: DateTime.utc_now(),
            source_copy_id: UUIDv7.generate(),
            source_copy_version: 1
          })

        assert_down_refused!()
        IsolatedRepo.delete!(cs)

        # 4. ONLY document_pending_resolutions blocks rollback
        pr =
          IsolatedRepo.insert!(%PendingResolution{
            document_id: doc.id,
            pending_id: UUIDv7.generate(),
            source_actor_id: actor.id,
            source_base_revision_id: rev.id,
            source_copy_id: UUIDv7.generate(),
            source_copy_version: 1,
            source_change: %{"operation" => "title"},
            before_revision_id: rev.id,
            after_revision_id: rev.id,
            carrier_actor_id: actor.id,
            carrier_copy_id: UUIDv7.generate(),
            carrier_copy_version: 1,
            resolved_by_actor_id: actor.id,
            outcome: :discarded,
            result_details: %{},
            proposal_count: 0,
            pending_count: 0
          })

        assert_down_refused!()

        # Remove ONLY this pending resolution row inside the disposable DB, then prove
        # down/0 succeeds cleanly once all 4 guarded states are absent (proving independence).
        IsolatedRepo.query!("ALTER TABLE document_pending_resolutions DISABLE TRIGGER USER")

        IsolatedRepo.delete_all(
          from(p in PendingResolution, where: p.pending_id == ^pr.pending_id)
        )

        IsolatedRepo.query!("ALTER TABLE document_pending_resolutions ENABLE TRIGGER USER")

        assert :ok =
                 Ecto.Migrator.down(IsolatedRepo, @migration_version, @migration_mod, log: false)

        refute IsolatedRepo.exists?(
                 from(sm in "schema_migrations", where: sm.version == ^@migration_version)
               )

        assert IsolatedRepo.get!(Document, doc.id).locked == nil

        assert :ok =
                 Ecto.Migrator.up(IsolatedRepo, @migration_version, @migration_mod, log: false)

        assert IsolatedRepo.exists?(
                 from(sm in "schema_migrations", where: sm.version == ^@migration_version)
               )

        assert IsolatedRepo.get!(Document, doc.id).locked == false
      end)

      # Verify unrelated sentinels in the regular test DB are 100% untouched.
      assert_sentinels_intact!(sentinels)
    end)
  end

  defp assert_down_refused! do
    assert_raise Postgrex.Error, ~r/dedicated locking or working-copy state exists/, fn ->
      Ecto.Migrator.down(IsolatedRepo, @migration_version, @migration_mod, log: false)
    end

    assert IsolatedRepo.exists?(
             from(sm in "schema_migrations", where: sm.version == ^@migration_version)
           )
  end

  defp create_dedicated_doc!(actor) do
    doc = IsolatedRepo.insert!(Document.new_dedicated())

    rev =
      IsolatedRepo.insert!(%DocumentRevision{
        document_id: doc.id,
        creator_id: actor.id,
        title: "Mig Title",
        is_latest: true
      })

    {doc, rev}
  end

  defp with_isolated_db(fun) do
    base = Repo.config()
    db_name = "rinto_pmo_mig_down_#{System.unique_integer([:positive])}"

    iso_config =
      base
      |> Keyword.take([:username, :password, :hostname, :port, :socket, :socket_dir, :ssl])
      |> Keyword.merge(
        database: db_name,
        pool: DBConnection.ConnectionPool,
        pool_size: 4,
        log: false
      )

    :ok = Postgres.storage_up(iso_config)

    try do
      {:ok, pid} = IsolatedRepo.start_link(iso_config)

      try do
        Ecto.Migrator.run(IsolatedRepo, @migrations_dir, :up, all: true, log: false)
        fun.()
      after
        if Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000)
      end
    after
      assert :ok == Postgres.storage_down(iso_config)
    end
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
