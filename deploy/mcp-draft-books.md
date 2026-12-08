# Draft books via MCP (RINTO-138)

A **draft book** is the UI name for a workset. It owns Markdown documents and independent static web prototypes. Markdown revisions cover the whole document, including any inline Sketchbook HTML fences. A standalone prototype has its own ID, entry path and files; it is not a document or a revision.

## Published tools and grants

Connect to `/mcp` with a [scoped MCP credential](mcp-credentials.md). Each row has its own grant, used for discovery and direct calls. Parent and child IDs are UUIDs; a document or prototype must belong to the specified book.

| Tool | Exact grant | Inputs and success result |
| --- | --- | --- |
| `draft_book-list` | `tool:workset_list` | Optional `q` matches title/description literally; `status` defaults to `open` (`completed` and `all` are also valid); separately, `archived` defaults to `false`. Returns `draft_books` with `id`, `title`, `description`, `status`, `archived_at` and `meta`. |
| `draft_book-create` | `tool:workset_create` | Required `title`, optional `description`, `status` and `meta`. Defaults to open and not archived. Returns a book summary. |
| `draft_book-update` | `tool:workset_update` | `draft_book_id` and the `title`, `description`, `status` and/or `meta` to change. Omitted fields are kept; `meta` is a whole JSON value replacement, and `null` clears it. Returns a book summary. |
| `draft_book-archive` | `tool:workset_archive` | `draft_book_id`; returns `id` and `archived_at`. |
| `draft_book-restore` | `tool:workset_restore` | `draft_book_id`; returns `id` and a cleared `archived_at`. |
| `draft_book-document_create` | `tool:workset_document_create` | `draft_book_id`, `title`, optional `markdown`; saves directly without a formal document or proposal. Returns `id` and `version: 1`. |
| `draft_book-show_document` | `tool:draft_book-show_document` | Required `draft_book_id` and `document_id`; reads the current document (including in archived books). Returns `id`, `draft_book_id`, `title`, `markdown`, `version`, `inserted_at` and `updated_at`. A missing document or a document outside the specified book is not found. |
| `draft_book-document_update` | `tool:workset_document_update` | `draft_book_id`, `document_id`, `base_version`, and optional `title` and/or whole `markdown`. Omission keeps a field; empty Markdown clears the body. Returns `id` and current `version`. |
| `draft_book-prototype_create` | `tool:draft_book-prototype_create` | `draft_book_id`, `title`, `entry_path`, `files`; returns `prototype_id`, `entry_path`, `ready` and `file_count`. |
| `draft_book-prototype_append_files` | `tool:draft_book-prototype_append_files` | `draft_book_id`, `prototype_id`, `files`; returns the same summary for that prototype. |

Completion does not lock a book. Archiving prevents edits to the book, documents and prototypes while preserving them, their history and the completion status. Restore to continue editing.

Use the version from a known copy of the document, such as the result of the last write in the same workflow. A stale `base_version` returns `stale_review_document` without changing the document or its history. Reconcile against the current body via `draft_book-show_document` (with its own grant) or the existing PMO UI before retrying; do not guess or just increment a stale version. The separately granted draft book resource exposes book details and the document directory, not bodies or revision IDs.

## Independent prototypes

Pass a non-empty `files` array of objects with a relative `path` and `content_base64` (standard Base64 of the original bytes). The `.html` or `.htm` entry can be missing at creation; `ready` becomes true only once the entry exists. Appends cannot change the entry path or replace files. If one member is invalid or causes a duplicate, file/directory conflict or size violation, the entire batch is rejected. For example, a batch with an existing `index.html` and a new `logo.png` writes neither. Existing [path and decoded-size constraints](workset-prototypes.md) apply (2 MiB per file, 5 MiB and 200 files per prototype).

The existing PMO web panel can preview a ready prototype when its separate preview origin is configured. MCP does not issue preview credentials. No replacement, deletion, new popup or new preview API is introduced.

## Publication delta

Seven existing operations return under new protocol names, reusing the seven exact stored grant keys above. All 12 `workset_*` and all 12 `review_*` protocol names are absent from the internal and public tool registries and cannot be called on `/mcp`, even with old grants. The two prototype tools use separate grants. RINTO-241 adds `draft_book-show_document` with its own grant; `tool:workset_document_show` does not authorize it. No other read tool, prompt, resource or resource template is added, and no token or data migration is required.
