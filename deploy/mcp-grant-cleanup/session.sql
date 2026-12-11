-- Run in one psql session. Set rinto_mcp.legacy_prefix from the approved
-- seven-key mapping before running this file. All objects are session-local.
CREATE TEMP VIEW draft_book_grant_pairs AS
SELECT current_setting('rinto_mcp.legacy_prefix') || suffix AS old_key,
       'tool:draft_book-' || suffix AS new_key
FROM unnest(ARRAY['list', 'create', 'update', 'archive', 'restore',
                  'document_create', 'document_update']) AS suffix;

CREATE TEMP VIEW draft_book_grant_inventory AS
SELECT c.id, c.actor_id, a.name AS actor,
       CASE
         WHEN c.revoked_at IS NOT NULL THEN 'revoked'
         WHEN a.source IN ('human', 'multica') AND a.enabled AND a.archived_at IS NULL THEN 'active'
         ELSE 'actor_unavailable'
       END AS status,
       c.capability_keys,
       ARRAY(SELECT old_key FROM draft_book_grant_pairs WHERE old_key = ANY(c.capability_keys)
             ORDER BY old_key COLLATE "C") AS target_old
FROM mcp_credentials AS c
LEFT JOIN actors AS a ON a.id = c.actor_id;

CREATE TEMP TABLE draft_book_grant_roster AS SELECT * FROM draft_book_grant_inventory WITH NO DATA;
ALTER TABLE draft_book_grant_roster ADD PRIMARY KEY (id);

CREATE TEMP TABLE draft_book_grant_decisions (
  id uuid PRIMARY KEY REFERENCES draft_book_grant_roster (id),
  approved_new text[] NOT NULL,
  deferred boolean NOT NULL
);
