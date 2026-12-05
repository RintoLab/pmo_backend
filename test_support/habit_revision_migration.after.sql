\set ON_ERROR_STOP on
-- Run after fact_v2_migration.before.sql and both revision migrations.
BEGIN;
DO $$
DECLARE
  existing_fact uuid := '00200000-0000-7000-8000-000000000001';
  existing_label uuid := '00400000-0000-7000-8000-000000000001';
  habit uuid := '11400000-0000-7000-8000-000000000001';
  actor uuid := '00100000-0000-7000-8000-000000000001';
  skill uuid := '11600000-0000-7000-8000-000000000001';
BEGIN
  IF to_regclass('habits') IS NOT NULL OR to_regclass('legacy_habits') IS NOT NULL OR
     to_regclass('habit_history_migration_review') IS NOT NULL THEN
    RAISE EXCEPTION 'Obsolete Habit storage still exists';
  END IF;

  IF (SELECT count(*) FROM facts WHERE type = 'fact') <> 3 OR
     EXISTS (SELECT FROM facts WHERE type <> 'fact') THEN
    RAISE EXCEPTION 'Fact type backfill failed or empty Habit migration fabricated rows';
  END IF;

  BEGIN
    UPDATE facts SET type = NULL WHERE id = existing_fact;
    RAISE EXCEPTION 'An empty type was accepted';
  EXCEPTION WHEN not_null_violation THEN NULL;
  END;

  BEGIN
    UPDATE facts SET type = 'unknown' WHERE id = existing_fact;
    RAISE EXCEPTION 'An unknown type was accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  INSERT INTO facts (id, type, actor_id, registered_at, registered_via)
    VALUES (habit, 'habit', actor, now(), '{}');
  INSERT INTO skill_records (id, actor_id, name, body, artifact_ref, recorded_at, recorded_via)
    VALUES (skill, actor, 'isolated', 'check', 'isolated:habit', now(), '{}');

  BEGIN
    INSERT INTO fact_labels (fact_id, label_id) VALUES (habit, existing_label);
    RAISE EXCEPTION 'Fact binding allowed a Habit identity';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;

  BEGIN
    INSERT INTO habit_labels (habit_id, label_id) VALUES (existing_fact, existing_label);
    RAISE EXCEPTION 'Habit binding allowed a Fact identity';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;

  BEGIN
    INSERT INTO skill_sources (skill_id, habit_id, covered_content_seq, recorded_at, recorded_via)
      VALUES (skill, existing_fact, 1, now(), '{}');
    RAISE EXCEPTION 'Skill source allowed a Fact identity';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
END $$;
ROLLBACK;
