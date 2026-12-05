\set ON_ERROR_STOP on
BEGIN;
INSERT INTO actors (id, kind, name, source, inserted_at, updated_at)
VALUES ('11100000-0000-7000-8000-000000000001', 'agent', 'Typed knowledge fixture', 'multica', now(), now());

INSERT INTO facts (id, actor_id, registered_at, registered_via) VALUES
  ('11200000-0000-7000-8000-000000000001', '11100000-0000-7000-8000-000000000001', now(), '{"original":true}');
INSERT INTO fact_revisions (id, fact_id, status, subject, statement, proposed_at, proposed_via, reviewed_at)
VALUES ('11300000-0000-7000-8000-000000000001', '11200000-0000-7000-8000-000000000001',
  'confirmed', 'Preserved fact', 'Existing formal statement', now(), '{}', now());
UPDATE facts SET current_revision_id = '11300000-0000-7000-8000-000000000001';

INSERT INTO habits (id, actor_id, body, reference, registered_at, registered_via, content_seq,
  last_confirmed_content_seq, confirmed_at, confirmed_by, archived_at, archived_by, archived_via,
  embedding, embedding_retry_at)
SELECT ('11400000-0000-7000-8000-00000000000' || n)::uuid,
  '11100000-0000-7000-8000-000000000001', body, 'legacy ref ' || n, timestamp '2026-01-01',
  '{"source":"legacy"}', seq, last_confirmed,
  CASE WHEN confirmed THEN timestamp '2026-01-02' END,
  CASE WHEN confirmed THEN '11100000-0000-7000-8000-000000000001'::uuid END,
  CASE WHEN archived THEN timestamp '2026-01-03' END,
  CASE WHEN archived THEN '11100000-0000-7000-8000-000000000001'::uuid END,
  CASE WHEN archived THEN '{"channel":"legacy archive"}'::jsonb END,
  CASE WHEN n = 1 THEN array_prepend(1.0, array_fill(0.0, ARRAY[1023]))::vector END,
  CASE WHEN n = 2 THEN timestamp '2026-01-04' END
FROM (VALUES (1, 'Known active body', 4, 4, true, false),
             (2, 'Known archived body', 2, 2, true, true),
             (3, 'Only unreviewed edit remains', 3, 2, false, false),
             (4, 'Archived pending body', 1, NULL, false, true),
             (5, 'Initial candidate', 1, NULL, false, false)
) src(n, body, seq, last_confirmed, confirmed, archived);

INSERT INTO knowledge_changes
  (id, resource_type, resource_id, action, version, performed_at, operator_id, channel)
VALUES (gen_random_uuid(), 'habit', '11400000-0000-7000-8000-000000000003',
  'edited', '{"content_seq":3}', timestamp '2026-01-05', '11100000-0000-7000-8000-000000000001', 'mcp');

INSERT INTO labels (id, name, value) VALUES ('11500000-0000-7000-8000-000000000001', 'topic', 'typed labels');
INSERT INTO fact_labels (fact_id, label_id)
VALUES ('11200000-0000-7000-8000-000000000001', '11500000-0000-7000-8000-000000000001');
INSERT INTO habit_labels (habit_id, label_id)
VALUES ('11400000-0000-7000-8000-000000000003', '11500000-0000-7000-8000-000000000001');

INSERT INTO skill_records (id, actor_id, name, body, artifact_ref, recorded_at, recorded_via, approved_at, approved_by)
SELECT ('11600000-0000-7000-8000-00000000000' || n)::uuid,
 '11100000-0000-7000-8000-000000000001', 'skill ' || n, 'fixture', 'migration:' || n, now(), '{}', now(),
 '11100000-0000-7000-8000-000000000001' FROM generate_series(1, 2) n;
INSERT INTO skill_sources (skill_id, habit_id, covered_content_seq, fully_covered, recorded_at, recorded_via)
SELECT ('11600000-0000-7000-8000-00000000000' || s)::uuid,
  ('11400000-0000-7000-8000-00000000000' || h)::uuid, seq, complete, timestamp '2026-01-06', '{"source":"legacy"}'
FROM (VALUES (1, 1, 4, true), (1, 2, 2, false), (1, 3, 2, true), (2, 3, 7, false), (2, 4, 1, false)) src(s,h,seq,complete);

-- Preserve independent fixture snapshots to detect silent rewrites.
CREATE TABLE fixture_habits_before AS TABLE habits;
CREATE TABLE fixture_skill_sources_before AS TABLE skill_sources;
CREATE TABLE fixture_fact_before AS TABLE facts;
CREATE TABLE fixture_revision_before AS TABLE fact_revisions;
COMMIT;
