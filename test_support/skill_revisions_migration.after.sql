-- Run after applying 20261207043407 to the seeded disposable DB.
DO $$
DECLARE
  approved constant uuid := '10000000-0000-7000-8000-000000000002';
  pending constant uuid := '10000000-0000-7000-8000-000000000003';
  exact_source constant uuid := '10000000-0000-7000-8000-000000000004';
  exact_revision constant uuid := '10000000-0000-7000-8000-000000000006';
  snapshot uuid;
BEGIN
  SELECT current_revision_id INTO STRICT snapshot FROM skill_records WHERE id = approved;
  IF snapshot IS NULL OR substring(snapshot::text from 15 for 1) <> '7'
    OR substring(snapshot::text from 20 for 1) NOT IN ('8', '9', 'a', 'b') THEN
    RAISE EXCEPTION 'Backfilled Skill revision ID is not UUIDv7: %', snapshot;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM skill_revisions WHERE id = snapshot AND skill_id = approved
      AND content_seq = 4 AND name = 'Approved Skill' AND body = 'Only surviving body' AND summary IS NULL
  ) OR (SELECT count(*) FROM skill_revisions WHERE skill_id = approved) <> 1 THEN
    RAISE EXCEPTION 'Approved Skill did not retain exactly its surviving snapshot';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM skill_records WHERE id = pending AND current_revision_id IS NULL AND approved_at IS NULL AND body = 'Unapproved body')
    OR EXISTS (SELECT 1 FROM skill_revisions WHERE skill_id = pending) THEN
    RAISE EXCEPTION 'Legacy pending Skill was promoted or lost';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM skill_revision_sources WHERE skill_revision_id = snapshot AND source_id = exact_source AND source_revision_id = exact_revision)
    OR (SELECT count(*) FROM skill_revision_sources WHERE skill_revision_id = snapshot) <> 1
    OR (SELECT count(*) FROM skill_sources WHERE skill_id = approved) <> 2 THEN
    RAISE EXCEPTION 'Legacy source pins were guessed, lost, or attached to the wrong revision';
  END IF;
END $$;
