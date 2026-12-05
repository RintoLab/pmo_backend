defmodule RintoPMO.Repo.Migrations.UnifyHabitRevisions do
  use Ecto.Migration

  def up do
    execute "LOCK TABLE facts, fact_revisions, habits, skill_sources, habit_labels IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM habits h JOIN facts f USING (id)) THEN
        RAISE EXCEPTION 'Habit/Fact identity collision: resolve the shared ID before migration';
      END IF;
    END $$
    """

    alter table(:facts) do
      add :type, :text, null: false, default: "fact"
      add :habit_reference, :text
      add :habit_last_legacy_confirmed_seq, :bigint
      add :habit_content_seq, :bigint
    end

    create constraint(:facts, :facts_type, check: "type IN ('fact', 'habit')")
    create unique_index(:facts, [:type, :id])

    alter table(:fact_revisions) do
      add :habit_content_seq, :bigint
    end

    create unique_index(:fact_revisions, [:fact_id, :habit_content_seq],
             where: "habit_content_seq IS NOT NULL"
           )

    # Never assign a new body to a sequence already mentioned by the old system,
    # even if the corresponding body is no longer available.
    execute """
    INSERT INTO facts (id, type, actor_id, registered_at, registered_via,
      archived_at, archived_by, archived_via, habit_reference,
      habit_last_legacy_confirmed_seq, habit_content_seq)
    SELECT h.id, 'habit', h.actor_id, h.registered_at, h.registered_via,
      h.archived_at, h.archived_by, h.archived_via, h.reference, h.last_confirmed_content_seq,
      greatest(h.content_seq, h.last_confirmed_content_seq, sources.max_seq)
    FROM habits h
    LEFT JOIN (SELECT habit_id, max(covered_content_seq) AS max_seq
               FROM skill_sources GROUP BY habit_id) sources ON sources.habit_id = h.id
    """

    # Only the latest stored body exists. Its review status is known, but the
    # original proposal audit for an overwritten row isn't stored on the row.
    # Prefer the edit journal; otherwise carry registration audit as backfill.
    execute """
    WITH migrated AS (
      INSERT INTO fact_revisions (id, fact_id, status, subject, statement, proposed_at, proposed_via,
        reviewed_at, reviewed_by, snapshot_backfilled, embedding, embedding_retry_at, habit_content_seq)
      SELECT gen_random_uuid(), h.id,
        CASE WHEN h.confirmed_at IS NULL THEN 'pending' ELSE 'confirmed' END,
        '', h.body, coalesce(edit.performed_at, h.registered_at),
        CASE WHEN edit.performed_at IS NULL THEN h.registered_via
             ELSE jsonb_strip_nulls(jsonb_build_object('actor_id', edit.operator_id,
               'channel', edit.channel, 'channel_subject', edit.channel_subject)) END,
        h.confirmed_at, CASE WHEN h.confirmed_at IS NOT NULL THEN h.confirmed_by END,
        true, h.embedding, h.embedding_retry_at, h.content_seq
      FROM habits h
      LEFT JOIN LATERAL (
        SELECT performed_at, operator_id, channel, channel_subject
        FROM knowledge_changes
        WHERE resource_type = 'habit' AND resource_id = h.id AND action = 'edited'
          AND version->>'content_seq' = h.content_seq::text
        ORDER BY performed_at DESC, id DESC LIMIT 1
      ) edit ON true
      RETURNING id, fact_id, status
    )
    UPDATE facts f SET
      current_revision_id = CASE WHEN m.status = 'confirmed' THEN m.id END,
      pending_revision_id = CASE WHEN m.status = 'pending' AND f.archived_at IS NULL THEN m.id END
    FROM migrated m WHERE f.id = m.fact_id
    """

    # Validate deferred revision-pointer FKs before adding new FKs to facts.
    execute "SET CONSTRAINTS ALL IMMEDIATE"

    rename table(:habits), to: table(:legacy_habits)

    for {table, key, type, delete} <- [
          {:skill_sources, :habit_id, :habit, ""},
          {:habit_labels, :habit_id, :habit, "ON DELETE CASCADE"},
          {:fact_labels, :fact_id, :fact, "ON DELETE CASCADE"}
        ] do
      execute """
      ALTER TABLE #{table}
        DROP CONSTRAINT #{table}_#{key}_fkey,
        ADD COLUMN target_type text GENERATED ALWAYS AS ('#{type}'::text) STORED,
        ADD CONSTRAINT #{table}_typed_target_fkey
          FOREIGN KEY (target_type, #{key}) REFERENCES facts (type, id) #{delete}
      """
    end

    # A frozen report, not synthetic revisions or a live approval queue.
    execute """
    CREATE TABLE habit_history_migration_review AS
    SELECT h.id AS habit_id, h.last_confirmed_content_seq AS content_seq,
      NULL::uuid AS skill_id, 'missing_confirmed_body'::text AS reason
    FROM legacy_habits h
    WHERE h.last_confirmed_content_seq IS NOT NULL AND
      (h.content_seq <> h.last_confirmed_content_seq OR h.confirmed_at IS NULL)
    UNION ALL
    SELECT s.habit_id, s.covered_content_seq, s.skill_id,
      CASE WHEN s.covered_content_seq <> h.content_seq THEN 'missing_skill_source_body'
           ELSE 'skill_source_not_currently_confirmed' END
    FROM skill_sources s JOIN legacy_habits h ON h.id = s.habit_id
    WHERE s.covered_content_seq <> h.content_seq OR h.confirmed_at IS NULL
    """
  end

  def down do
    raise Ecto.MigrationError,
          "Habit revisions cannot be downgraded losslessly; restore a pre-migration backup"
  end
end
