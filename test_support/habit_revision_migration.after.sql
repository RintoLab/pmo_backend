\set ON_ERROR_STOP on
DO $$
DECLARE
  wrong_count integer;
BEGIN
  IF (SELECT count(*) FROM facts WHERE type = 'fact') <> 1 OR NOT EXISTS (
    SELECT FROM facts f JOIN fixture_fact_before old USING (id)
      JOIN fact_revisions r ON r.id = f.current_revision_id
      JOIN fixture_revision_before prior ON prior.id = r.id
    WHERE to_jsonb(f) - ARRAY['type','habit_reference','habit_last_legacy_confirmed_seq','habit_content_seq'] = to_jsonb(old)
      AND to_jsonb(r) - 'habit_content_seq' = to_jsonb(prior)
  ) THEN RAISE EXCEPTION 'Existing Fact or current revision changed'; END IF;

  IF EXISTS (TABLE fixture_habits_before EXCEPT TABLE legacy_habits) OR
     EXISTS (TABLE legacy_habits EXCEPT TABLE fixture_habits_before) THEN
    RAISE EXCEPTION 'Legacy Habit rows changed';
  END IF;

  IF (SELECT count(*) FROM facts WHERE type = 'habit') <> 5 OR
     (SELECT count(*) FROM fact_revisions r JOIN facts f ON f.id = r.fact_id WHERE f.type = 'habit') <> 5 THEN
    RAISE EXCEPTION 'A Habit identity or body was lost, or an unavailable body was invented';
  END IF;

  SELECT count(*) INTO wrong_count
  FROM fixture_habits_before h
  LEFT JOIN facts f ON f.id = h.id
  LEFT JOIN fact_revisions r ON r.fact_id = h.id AND r.habit_content_seq = h.content_seq
  WHERE f.type IS DISTINCT FROM 'habit'
     OR f.actor_id IS DISTINCT FROM h.actor_id
     OR f.registered_at IS DISTINCT FROM h.registered_at
     OR f.registered_via IS DISTINCT FROM h.registered_via
     OR f.habit_reference IS DISTINCT FROM h.reference
     OR f.archived_at IS DISTINCT FROM h.archived_at
     OR f.archived_by IS DISTINCT FROM h.archived_by
     OR f.archived_via IS DISTINCT FROM h.archived_via
     OR f.habit_last_legacy_confirmed_seq IS DISTINCT FROM h.last_confirmed_content_seq
     OR r.statement IS DISTINCT FROM h.body
     OR r.applies_to IS NOT NULL OR r.base_revision_id IS NOT NULL
     OR r.snapshot_backfilled IS DISTINCT FROM true
     OR r.reviewed_at IS DISTINCT FROM h.confirmed_at OR r.reviewed_by IS DISTINCT FROM h.confirmed_by
     OR r.embedding::text IS DISTINCT FROM h.embedding::text
     OR r.embedding_retry_at IS DISTINCT FROM h.embedding_retry_at
     OR r.status IS DISTINCT FROM CASE WHEN h.confirmed_at IS NOT NULL THEN 'confirmed' ELSE 'pending' END
     OR f.current_revision_id IS DISTINCT FROM CASE WHEN h.confirmed_at IS NOT NULL THEN r.id END
     OR f.pending_revision_id IS DISTINCT FROM CASE WHEN h.confirmed_at IS NULL AND h.archived_at IS NULL THEN r.id END;
  IF wrong_count > 0 THEN RAISE EXCEPTION 'Habit snapshot, review, embedding, or pointers changed'; END IF;

  IF NOT EXISTS (SELECT FROM facts f JOIN fact_revisions r ON f.pending_revision_id = r.id
    WHERE f.id = '11400000-0000-7000-8000-000000000003' AND f.habit_content_seq = 7
      AND r.proposed_at = timestamp '2026-01-05' AND r.proposed_via->>'channel' = 'mcp') THEN
    RAISE EXCEPTION 'Original edit audit or sequence high water mark was lost';
  END IF;

  IF EXISTS (TABLE fixture_skill_sources_before EXCEPT
    SELECT skill_id, habit_id, recorded_at, recorded_via, covered_content_seq, fully_covered FROM skill_sources) OR
    (SELECT count(*) FROM skill_sources) <> (SELECT count(*) FROM fixture_skill_sources_before) OR
    (SELECT count(*) FROM skill_records WHERE approved_at IS NOT NULL) <> 2 THEN
    RAISE EXCEPTION 'A Skill source drifted from its original identity, version or approval';
  END IF;

  IF (SELECT array_agg(reason || ':' || content_seq ORDER BY reason, content_seq) FROM habit_history_migration_review)
    IS DISTINCT FROM ARRAY['missing_confirmed_body:2', 'missing_skill_source_body:2',
      'missing_skill_source_body:7', 'skill_source_not_currently_confirmed:1'] THEN
    RAISE EXCEPTION 'Unresolved history was not reported exactly';
  END IF;

  IF (SELECT count(*) FROM fact_labels WHERE target_type = 'fact') <> 1 OR
     (SELECT count(*) FROM habit_labels WHERE target_type = 'habit') <> 1 THEN
    RAISE EXCEPTION 'Labels changed';
  END IF;

  BEGIN
    INSERT INTO fact_labels (fact_id, label_id) VALUES
      ('11400000-0000-7000-8000-000000000003', '11500000-0000-7000-8000-000000000001');
    RAISE EXCEPTION 'Fact binding allowed a Habit identity';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;

  BEGIN
    INSERT INTO habit_labels (habit_id, label_id) VALUES
      ('11200000-0000-7000-8000-000000000001', '11500000-0000-7000-8000-000000000001');
    RAISE EXCEPTION 'Habit binding allowed a Fact identity';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;

  BEGIN
    INSERT INTO skill_sources (skill_id, habit_id, covered_content_seq, recorded_at, recorded_via) VALUES
      ('11600000-0000-7000-8000-000000000001', '11200000-0000-7000-8000-000000000001', 1, now(), '{}');
    RAISE EXCEPTION 'Skill source allowed a Fact identity';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
END $$;
SELECT 'Habit revision migration assertions passed' AS outcome;
