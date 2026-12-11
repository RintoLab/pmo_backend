WITH observed AS (
  SELECT r.id, r.actor_id, i.status, r.status AS frozen_status,
         i.actor_id IS NOT DISTINCT FROM r.actor_id AS same_actor,
         r.target_old,
         ARRAY(SELECT old_key FROM draft_book_grant_pairs
               WHERE old_key = ANY(r.capability_keys)) AS expected_old,
         COALESCE(d.deferred, FALSE) AS deferred,
         COALESCE(d.approved_new, ARRAY[]::text[]) AS approved_new,
         ARRAY(SELECT old_key FROM draft_book_grant_pairs
               WHERE old_key = ANY(r.target_old) AND old_key = ANY(i.capability_keys)
               ORDER BY old_key COLLATE "C") AS still_old,
         ARRAY(SELECT new_key FROM draft_book_grant_pairs
               WHERE old_key = ANY(r.target_old) AND new_key = ANY(i.capability_keys)
               ORDER BY new_key COLLATE "C") AS still_new,
         ARRAY(SELECT new_key FROM draft_book_grant_pairs
               WHERE old_key = ANY(r.target_old)) AS eligible_new
  FROM draft_book_grant_roster AS r
  LEFT JOIN draft_book_grant_inventory AS i ON i.id = r.id
  LEFT JOIN draft_book_grant_decisions AS d ON d.id = r.id
), checked AS (
  SELECT *, cardinality(still_old) = 0 AND still_new @> approved_new
             AND approved_new @> still_new AS exact_grants,
         approved_new <@ eligible_new AS valid_approval,
         -- Every real roster row was exported with at least one mapped old key.
         -- Do not let an unrecognized or missing target turn into an empty grant set.
         (cardinality(expected_old) > 0 AND target_old <@ expected_old
          AND target_old @> expected_old) IS TRUE AS valid_target
  FROM observed
), classified AS (
  SELECT id, actor_id, status, target_old, expected_old, approved_new, still_old, still_new,
         CASE
           WHEN status IS NULL OR NOT same_actor OR NOT valid_approval OR NOT valid_target THEN 'roster_error'
           WHEN status = 'revoked' AND frozen_status = 'revoked' THEN 'historical_revocation'
           WHEN status = 'revoked' THEN 'revoked_during_cleanup'
           WHEN status = 'actor_unavailable' THEN 'actor_unavailable'
           WHEN deferred THEN 'deferred'
           WHEN NOT exact_grants THEN 'pending'
           WHEN cardinality(approved_new) = 0 THEN 'cleared'
           ELSE 'regranted'
         END AS disposition,
         status = 'active' AND NOT exact_grants AS active_mismatch
  FROM checked
), totals AS (
  SELECT count(*) AS active_with_old
  FROM draft_book_grant_inventory
  WHERE status = 'active' AND cardinality(target_old) > 0
), counts AS (
  SELECT disposition, count(*) AS n FROM classified GROUP BY disposition
)
SELECT active_with_old,
       active_with_old = 0 AND NOT EXISTS (
         SELECT FROM classified WHERE active_mismatch OR disposition = 'roster_error'
       ) AS can_close,
       COALESCE((SELECT jsonb_object_agg(disposition, n) FROM counts), '{}'::jsonb) AS counts,
       COALESCE((SELECT jsonb_agg(to_jsonb(classified) ORDER BY id) FROM classified), '[]'::jsonb) AS rows
FROM totals;
