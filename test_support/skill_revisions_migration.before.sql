-- Run only in a disposable DB migrated to 20261206143648.
BEGIN;
INSERT INTO actors (id, kind, source, name, inserted_at, updated_at)
VALUES ('10000000-0000-7000-8000-000000000001', 'agent', 'multica', 'Skill fixture', now(), now());

INSERT INTO skill_records (id, name, body, content_seq, artifact_ref, actor_id, recorded_at, recorded_via, approved_at, approved_by)
VALUES
  ('10000000-0000-7000-8000-000000000002', 'Approved Skill', 'Only surviving body', 4,
   'legacy-approved', '10000000-0000-7000-8000-000000000001', now(), '{}', now(), '10000000-0000-7000-8000-000000000001'),
  ('10000000-0000-7000-8000-000000000003', 'Pending Skill', 'Unapproved body', 2,
   'legacy-pending', '10000000-0000-7000-8000-000000000001', now(), '{}', NULL, NULL);

INSERT INTO facts (id, type, actor_id, registered_at, registered_via, habit_content_seq)
VALUES
  ('10000000-0000-7000-8000-000000000004', 'habit', '10000000-0000-7000-8000-000000000001', now(), '{}', 2),
  ('10000000-0000-7000-8000-000000000005', 'habit', '10000000-0000-7000-8000-000000000001', now(), '{}', 2);

INSERT INTO fact_revisions (id, fact_id, subject, statement, proposed_at, proposed_via, reviewed_at, status, habit_content_seq)
VALUES
  ('10000000-0000-7000-8000-000000000006', '10000000-0000-7000-8000-000000000004', 'Habit One', 'Cited body', now(), '{}', now(), 'confirmed', 1),
  ('10000000-0000-7000-8000-000000000007', '10000000-0000-7000-8000-000000000004', 'Habit One', 'Later body', now(), '{}', now(), 'confirmed', 2),
  ('10000000-0000-7000-8000-000000000008', '10000000-0000-7000-8000-000000000005', 'Habit Two', 'Only latest survives', now(), '{}', now(), 'confirmed', 2);

UPDATE facts SET current_revision_id = CASE
  WHEN id = '10000000-0000-7000-8000-000000000004' THEN '10000000-0000-7000-8000-000000000007'::uuid
  ELSE '10000000-0000-7000-8000-000000000008'::uuid END
WHERE id IN ('10000000-0000-7000-8000-000000000004', '10000000-0000-7000-8000-000000000005');

INSERT INTO skill_sources (skill_id, habit_id, covered_content_seq, fully_covered, recorded_at, recorded_via)
VALUES
  ('10000000-0000-7000-8000-000000000002', '10000000-0000-7000-8000-000000000004', 1, true, now(), '{}'),
  ('10000000-0000-7000-8000-000000000002', '10000000-0000-7000-8000-000000000005', 1, true, now(), '{}');
COMMIT;
