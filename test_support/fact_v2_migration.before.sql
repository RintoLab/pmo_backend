\set ON_ERROR_STOP on
BEGIN;
INSERT INTO actors (id, kind, name, source, inserted_at, updated_at)
VALUES ('00100000-0000-7000-8000-000000000001', 'agent', 'Migration fixture', 'multica', now(), now());
INSERT INTO facts (id, actor_id, subject, applies_to, registered_at, registered_via, archived_at)
SELECT ('00200000-0000-7000-8000-00000000000' || n)::uuid,
  '00100000-0000-7000-8000-000000000001', 'Old title ' || n, 'v1', now(), '{}',
  CASE WHEN n = 3 THEN now() END
FROM generate_series(1, 3) n;
INSERT INTO fact_revisions (id, fact_id, base_revision_id, statement, evidence, proposed_at, proposed_via, confirmed_at)
SELECT ('00300000-0000-7000-8000-00000000000' || r)::uuid,
  ('00200000-0000-7000-8000-00000000000' || f)::uuid,
  (CASE WHEN base IS NOT NULL THEN '00300000-0000-7000-8000-00000000000' || base END)::uuid,
  'Statement ' || r, CASE WHEN r = 1 THEN 'Historical evidence' END,
  timestamp '2026-01-01' + t * interval '1 second', '{}', CASE WHEN confirmed THEN now() END
FROM (VALUES (1, 1, NULL, 1, true), (2, 1, 1, 2, true), (3, 1, 2, 3, false),
             (4, 1, 2, 4, false), (5, 1, 1, 5, false), (6, 2, NULL, 1, false),
             (7, 2, NULL, 1, false), (8, 3, NULL, 1, false)) AS rows(r, f, base, t, confirmed);
UPDATE facts SET current_revision_id = '00300000-0000-7000-8000-000000000002'
WHERE id = '00200000-0000-7000-8000-000000000001';
INSERT INTO labels (id, name, value) VALUES ('00400000-0000-7000-8000-000000000001', 'topic', 'preserved');
INSERT INTO fact_labels (fact_id, label_id) VALUES ('00200000-0000-7000-8000-000000000003', '00400000-0000-7000-8000-000000000001');
COMMIT;
