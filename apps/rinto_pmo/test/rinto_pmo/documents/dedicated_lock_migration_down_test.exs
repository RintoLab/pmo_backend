defmodule RintoPMO.Documents.DedicatedLockMigrationDownTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Actors.Actor

  alias RintoPMO.Documents.{
    ChangeSnapshot,
    ContentBlocks,
    ContentRevision,
    Document,
    NativeDocuments,
    PendingResolution,
    RevisionEvent,
    Scope,
    WorkingCopy
  }

  alias RintoPMO.Repo

  @migration_version 20_261_231_113_025
  @migration_path Path.expand(
                    "../../../priv/repo/migrations/20261231113025_allow_dedicated_document_locking.exs",
                    __DIR__
                  )

  setup_all do
    [{mod, _}] = Code.require_file(@migration_path)
    {:ok, migration_mod: mod}
  end

  setup do
    Sandbox.mode(Repo, :auto)

    actor =
      Repo.insert!(%Actor{
        name: "MigOwner-#{System.unique_integer([:positive])}",
        kind: :human,
        source: :human,
        enabled: true
      })

    on_exit(fn ->
      Sandbox.mode(Repo, :auto)
      Repo.query!("TRUNCATE document_pending_resolutions")

      for doc_id <- Repo.all(from d in Document, where: not d.is_native, select: d.id) do
        cleanup_doc!(doc_id)
      end

      Repo.delete_all(from a in Actor, where: a.id == ^actor.id)
      Repo.query!("TRUNCATE oban_jobs, bus_receipts RESTART IDENTITY CASCADE")
      Sandbox.mode(Repo, :manual)
    end)

    %{actor: actor}
  end

  defp create_dedicated_doc!(actor) do
    doc = Repo.insert!(Document.new_dedicated())
    {:ok, source} = ContentBlocks.source("Mig Title", "Mig Body")
    blocks = ContentBlocks.initialize(source, actor.id)

    {:ok, rev} =
      Repo.transact(fn repo ->
        ContentRevision.append_dedicated(repo, actor, {doc, nil}, blocks, :create)
      end)

    {doc, rev}
  end

  defp cleanup_doc!(doc_id) do
    Repo.query!("TRUNCATE document_pending_resolutions")
    Repo.delete_all(from cs in ChangeSnapshot, where: cs.document_id == ^doc_id)
    Repo.delete_all(from wc in WorkingCopy, where: wc.document_id == ^doc_id)
    Repo.delete_all(from re in RevisionEvent, where: re.document_id == ^doc_id)
    Repo.delete_all(from d in Document, where: d.id == ^doc_id)
  end

  test "real migration down/0 refuses rollback for locked=true, working copies, snapshots, and pending resolutions",
       %{actor: actor, migration_mod: mod} do
    # 1. Dedicated document with locked = true
    {doc1, r1} = create_dedicated_doc!(actor)

    {:ok, _} =
      Repo.transact(fn repo ->
        {:ok, d, h} = Scope.locked_any_head(repo, doc1.id, :write)

        NativeDocuments.set_lock_locked(repo, d, h, actor, %{
          "base_revision_id" => r1.id,
          "locked" => true,
          "expected_locked" => false
        })
      end)

    assert_raise Postgrex.Error, ~r/dedicated locking or working-copy state exists/, fn ->
      Ecto.Migrator.down(Repo, @migration_version, mod, log: false)
    end

    assert Repo.exists?(from sm in "schema_migrations", where: sm.version == ^@migration_version)
    assert Repo.get!(Document, doc1.id).locked == true
    cleanup_doc!(doc1.id)

    # 2. Dedicated document with locked = false but a row in document_working_copies
    {doc2, r2} = create_dedicated_doc!(actor)

    Repo.insert!(%WorkingCopy{
      document_id: doc2.id,
      base_revision_id: r2.id,
      actor_id: actor.id,
      version: 1,
      body: %{"title" => "WC", "blocks" => []},
      pending: []
    })

    assert_raise Postgrex.Error, ~r/dedicated locking or working-copy state exists/, fn ->
      Ecto.Migrator.down(Repo, @migration_version, mod, log: false)
    end

    assert Repo.exists?(from sm in "schema_migrations", where: sm.version == ^@migration_version)
    cleanup_doc!(doc2.id)

    # 3. Dedicated document with locked = false but a row in document_change_snapshots
    {doc3, r3} = create_dedicated_doc!(actor)

    Repo.insert!(%ChangeSnapshot{
      document_id: doc3.id,
      base_revision_id: r3.id,
      actor_id: actor.id,
      change: %{"operation" => "title", "after" => "New"},
      computed_at: DateTime.utc_now(),
      source_copy_id: UUIDv7.generate(),
      source_copy_version: 1
    })

    assert_raise Postgrex.Error, ~r/dedicated locking or working-copy state exists/, fn ->
      Ecto.Migrator.down(Repo, @migration_version, mod, log: false)
    end

    assert Repo.exists?(from sm in "schema_migrations", where: sm.version == ^@migration_version)
    cleanup_doc!(doc3.id)

    # 4. Dedicated document with locked = false but a row in document_pending_resolutions
    {doc4, r4} = create_dedicated_doc!(actor)

    Repo.insert!(%PendingResolution{
      document_id: doc4.id,
      pending_id: UUIDv7.generate(),
      source_actor_id: actor.id,
      source_base_revision_id: r4.id,
      source_copy_id: UUIDv7.generate(),
      source_copy_version: 1,
      source_change: %{"operation" => "title"},
      before_revision_id: r4.id,
      after_revision_id: r4.id,
      carrier_actor_id: actor.id,
      carrier_copy_id: UUIDv7.generate(),
      carrier_copy_version: 1,
      resolved_by_actor_id: actor.id,
      outcome: :discarded,
      result_details: %{},
      proposal_count: 0,
      pending_count: 0
    })

    assert_raise Postgrex.Error, ~r/dedicated locking or working-copy state exists/, fn ->
      Ecto.Migrator.down(Repo, @migration_version, mod, log: false)
    end

    assert Repo.exists?(from sm in "schema_migrations", where: sm.version == ^@migration_version)
    cleanup_doc!(doc4.id)
  end
end
