-- Run in one psql session. All objects are session-local.
-- Spec v14 §2.1. Freeze and reconcile against these exact pairs, never a session setting.
CREATE TEMP VIEW draft_book_grant_pairs (old_key, new_key) AS
VALUES ('tool:workset_list', 'tool:draft_book-list'),
       ('tool:workset_create', 'tool:draft_book-create'),
       ('tool:workset_update', 'tool:draft_book-update'),
       ('tool:workset_archive', 'tool:draft_book-archive'),
       ('tool:workset_restore', 'tool:draft_book-restore'),
       ('tool:workset_document_create', 'tool:draft_book-document_create'),
       ('tool:workset_document_update', 'tool:draft_book-document_update');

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
