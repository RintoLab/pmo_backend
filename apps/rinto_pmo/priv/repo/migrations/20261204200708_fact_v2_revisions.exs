defmodule RintoPMO.Repo.Migrations.FactV2Revisions do
  use Ecto.Migration

  def up do
    execute "LOCK TABLE facts, fact_revisions IN ACCESS EXCLUSIVE MODE"

    rename table(:fact_revisions), :confirmed_at, to: :reviewed_at
    rename table(:fact_revisions), :confirmed_by, to: :reviewed_by

    alter table(:fact_revisions) do
      add :subject, :text
      add :applies_to, :text
      add :status, :text, null: false, default: "pending"
      add :snapshot_backfilled, :boolean, null: false, default: false
    end

    alter table(:facts) do
      add :pending_revision_id, :binary_id
    end

    execute """
    UPDATE fact_revisions r SET subject = f.subject, applies_to = f.applies_to,
      status = CASE WHEN r.reviewed_at IS NULL THEN 'pending' ELSE 'confirmed' END,
      snapshot_backfilled = true
    FROM facts f WHERE f.id = r.fact_id
    """

    # A UUID or heap order is not evidence of commit order for ties. Record
    # every tied latest contender and leave that fact without an appraisable target.
    execute """
    CREATE TABLE fact_pending_migration_review AS
    WITH ranked AS (
      SELECT r.fact_id, r.id AS revision_id, r.proposed_at,
        rank() OVER (PARTITION BY r.fact_id ORDER BY r.proposed_at DESC) AS position,
        count(*) OVER (PARTITION BY r.fact_id, r.proposed_at) AS tied
      FROM fact_revisions r JOIN facts f ON f.id = r.fact_id
      WHERE f.archived_at IS NULL AND r.status = 'pending'
        AND r.base_revision_id IS NOT DISTINCT FROM f.current_revision_id
    ), chosen AS (
      UPDATE facts f SET pending_revision_id = r.revision_id
      FROM ranked r WHERE f.id = r.fact_id AND r.position = 1 AND r.tied = 1
    )
    SELECT fact_id, revision_id, proposed_at FROM ranked WHERE position = 1 AND tied > 1
    """

    alter table(:fact_revisions) do
      modify :subject, :text, null: false
    end

    alter table(:facts) do
      remove :subject
      remove :applies_to
    end

    create constraint(:fact_revisions, :fact_revision_review_state,
             check:
               "(status = 'pending' AND reviewed_at IS NULL AND reviewed_by IS NULL) OR " <>
                 "(status IN ('confirmed', 'rejected') AND reviewed_at IS NOT NULL)"
           )

    create index(:fact_revisions, [:proposed_at, :id], where: "status = 'rejected'")
    create unique_index(:fact_revisions, [:fact_id, :id, :status])

    # Deferred because an approval updates both the revision and its pointers.
    execute """
    ALTER TABLE facts
      ADD COLUMN current_status text GENERATED ALWAYS AS ('confirmed'::text) STORED,
      ADD COLUMN pending_status text GENERATED ALWAYS AS ('pending'::text) STORED,
      ADD CONSTRAINT fact_current_confirmed FOREIGN KEY (id, current_revision_id, current_status)
        REFERENCES fact_revisions (fact_id, id, status) DEFERRABLE INITIALLY DEFERRED,
      ADD CONSTRAINT fact_pending_unreviewed FOREIGN KEY (id, pending_revision_id, pending_status)
        REFERENCES fact_revisions (fact_id, id, status) DEFERRABLE INITIALLY DEFERRED,
      ADD CONSTRAINT fact_archived_not_reviewable CHECK (archived_at IS NULL OR pending_revision_id IS NULL),
      ADD CONSTRAINT fact_distinct_pointers CHECK (current_revision_id <> pending_revision_id)
    """

    create table(:fact_exploration_requests, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :fact_id, :binary_id, null: false
      add :revision_id, :binary_id, null: false
    end

    execute """
    ALTER TABLE fact_exploration_requests ADD CONSTRAINT fact_exploration_target
      FOREIGN KEY (fact_id, revision_id) REFERENCES fact_revisions (fact_id, id)
    """
  end

  def down do
    raise Ecto.MigrationError,
          "Fact v2 snapshots and review decisions cannot be downgraded losslessly"
  end
end
