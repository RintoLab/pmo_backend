\set ON_ERROR_STOP on
DO $$
DECLARE
  f1 uuid := '00200000-0000-7000-8000-000000000001';
  f2 uuid := '00200000-0000-7000-8000-000000000002';
  f3 uuid := '00200000-0000-7000-8000-000000000003';
  r1 uuid := '00300000-0000-7000-8000-000000000001';
  r2 uuid := '00300000-0000-7000-8000-000000000002';
  r4 uuid := '00300000-0000-7000-8000-000000000004';
BEGIN
  IF NOT EXISTS (SELECT FROM facts WHERE id = f1 AND current_revision_id = r2 AND pending_revision_id = r4)
    OR NOT EXISTS (SELECT FROM facts WHERE id = f2 AND pending_revision_id IS NULL)
    OR NOT EXISTS (SELECT FROM facts WHERE id = f3 AND pending_revision_id IS NULL AND archived_at IS NOT NULL)
    OR (SELECT count(*) FROM fact_revisions WHERE fact_id IN (f1, f2, f3) AND snapshot_backfilled AND applies_to = 'v1') <> 8
    OR (SELECT count(*) FROM fact_revisions WHERE fact_id = f1 AND status = 'confirmed' AND reviewed_at IS NOT NULL) <> 2
    OR EXISTS (SELECT FROM fact_revisions WHERE fact_id IN (f1, f2, f3) AND status = 'rejected')
    OR NOT EXISTS (SELECT FROM fact_revisions WHERE id = r1 AND subject = 'Old title 1' AND evidence = 'Historical evidence')
    OR (SELECT array_agg(right(revision_id::text, 1) ORDER BY revision_id) FROM fact_pending_migration_review WHERE fact_id = f2) IS DISTINCT FROM ARRAY['6','7']
    OR NOT EXISTS (SELECT FROM fact_labels b JOIN labels l ON l.id = b.label_id WHERE b.fact_id = f3 AND l.value = 'preserved')
  THEN
    RAISE EXCEPTION 'fact v2 migration did not preserve expected history, pointers, ties or labels';
  END IF;

  BEGIN
    UPDATE facts SET current_revision_id = r4, pending_revision_id = NULL WHERE id = f1;
    SET CONSTRAINTS fact_current_confirmed IMMEDIATE;
    RAISE EXCEPTION 'unconfirmed revision accepted as a current pointer';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
END $$;
