# Draft books and Sketchbook via MCP

**Draft Book** (草稿本) is the UI name for a workset. **Sketchbook** (画本) is the preview in a draft book document's reading view, not a separate entity. The RINTO-108 design and RINTO-110 frontend implementation store each named prototype as a closed, top-level `html` fence in the document's Markdown. Two designs A/B in one document can both be present in **one** saved document version. A saved revision is a snapshot of the **entire** document, not a design entry.

## Existing tools, in UI terms

| Draft book action | MCP tool | Key input/result |
| --- | --- | --- |
| Find a draft book | `workset_list` | `q` matches title or description literally; returns `worksets` with `id` and `meta`. Defaults to `status: "open"` and `archived: false` independently. Use `status: "all"` for open and completed, and a separate `archived: true` search for archived books. |
| Inspect a book | `workset_show` | `workset_id`; book details and `documents` directory, without bodies. |
| Create a book | `workset_create` | `title`; optional `description`, `meta`, `status`; result `id` is the `workset_id`. No project or topic required. |
| Edit book details / finish / reopen | `workset_update` | `workset_id`; `status: "completed"` does not make the book read-only. Supplying `meta` replaces it; omission preserves it, `null` clears it. |
| Archive / restore a book | `workset_archive`, `workset_restore` | `workset_id`; archived books remain readable but need restoring before edits. |
| Find a document | `workset_document_list` | `workset_id`, optional literal `q` over titles and Markdown; returns `documents` without bodies. |
| Read current source | `workset_document_show` | `workset_id`, `document_id`; returns the whole `markdown` and current `version`. |
| Save a new document | `workset_document_create` | `workset_id`, `title`, `markdown` (optional); returns `id` (the `document_id`) and `version` (starts at 1). Saves directly, without a proposal. |
| Update designs or prose | `workset_document_update` | `workset_id`, `document_id`, `base_version`; optional `title` and/or replacement `markdown`. Omission preserves a field; empty Markdown clears the body. |
| Find saved revisions | `workset_document_revisions` | `workset_id`, `document_id`; returns `revisions` newest first, with `version` and `id`, no bodies. |
| Read historical source | `workset_document_revision` | Same IDs plus `revision_id` (the revision's `id`, **not** its `version`); returns the snapshot including Markdown. |

Connect to `/mcp` with a [scoped MCP credential](mcp-credentials.md) issued for the caller and granted the required `tool:workset_…` keys. Check availability with `tools/list`; a server registering a tool does not grant access to it. Do not use or share the PMO web Bearer for MCP. The examples below are tool names and argument objects, not HTTP API routes.

### Compatibility and limits

- Keep `workset_*`, `workset_id`, `/api/v1/worksets`, `/worksets` unchanged for operational clients. RINTO-127 replaces the internal citation with `rinto://draft_book/<id>` and publishes the book's stable `/r/draft_book/<id>` URL. New clients use these names. Existing `review_*` tools (same suffix for each row above) and `/api/v1/reviews` still reach the same data. The legacy MCP aliases use `review_id` for the parent ID and `reviews` for the list wrapper. Grants remain canonical (`tool:workset_list`, not `tool:review_list`). Legacy error codes such as `stale_review_document` remain unchanged. No migration or reissue is needed for the terminology change.
- There is no per-design ID, list, patch or history tool. Read the document and locate the named blocks in the Markdown. Use distinct fence titles within a document so a reviewer can identify each design; these titles are labels, not keys. Writing a document does not validate the fences, execute an example or report preview status. There is no MCP preview link generator or preview runner; don't add a second API that stores or executes the same content.
- Use self-contained HTML with inline CSS/JS, and `data:` for images. No CDN, API, external fonts or relative assets. Opening a document does not run a prototype: a person must select a design. Switching or closing discards the running instance; interactions do not write back. Plain Markdown, the editor's preview and revision history remain static. If the isolated preview origin is missing or invalid, the design buttons are disabled; do not try to run the code on the PMO origin. The frontend's `deploy/sketchbook/README.md` describes setup and sandbox limits.

## Worked example: one document, two named designs

1. Call `workset_list` with `{"q":"Workspace prototype","status":"all"}`. Compare candidates' `meta` (e.g. repo, branch and purpose); don't assume titles are unique. If several match, ask which to use. If no suitable book exists and a new one is intended, call `workset_create` with `{"title":"Workspace prototype","description":"Checklist and board design review","meta":{"purpose":"Compare A and B"}}`. Keep the selected/created book's `id` as `BOOK`.
2. Call `workset_show` with `{"workset_id":"BOOK"}` to see what is already saved. For a new draft, call `workset_document_create` with `{"workset_id":"BOOK","title":"Today's workspace","markdown":"<the full Markdown below>"}`. Substitute the real UUID and pass the Markdown as one string with real newlines (use your client's JSON encoder). Keep the result's `id` as `DOC`.

````markdown
# Today's workspace
Compare the checklist with the board.

```html title="A · Checklist"
<label><input id="review" type="checkbox"> Review copy</label>
<p>Done: <output id="count">0</output></p>
<script>
  const review = document.getElementById('review');
  review.onchange = () => { document.getElementById('count').value = review.checked ? '1' : '0'; };
</script>
```

```html title="B · Board"
<style>main { display: flex; gap: 2rem; }</style>
<main>
  <section><h2>To do</h2><button id="card">Review copy</button></section>
  <section id="done"><h2>Done</h2></section>
</main>
<script>
  const card = document.getElementById('card');
  card.onclick = () => document.getElementById('done').append(card);
</script>
```
````

3. Call `workset_document_show` with `{"workset_id":"BOOK","document_id":"DOC"}`. Keep both the returned `markdown` and `version`. Edit just the text of A in your copy, retaining B and the prose, then call `workset_document_update` with `{"workset_id":"BOOK","document_id":"DOC","base_version":1,"markdown":"<the entire edited Markdown>"}`. Use `1` only if that is the version just read. On `stale_review_document` (the underlying conflict is 409), reread and reconcile with the concurrent changes before attempting another write. Don't just substitute a newer version number into the original write.
4. Call `workset_document_revisions` with `{"workset_id":"BOOK","document_id":"DOC"}`. Take the row with `version: 1` and pass its `id` in `workset_document_revision` with `{"workset_id":"BOOK","document_id":"DOC","revision_id":"REV"}` to read the original A **and** B. To restore that source as the current document, explicitly save the snapshot Markdown against the latest version; this creates a new revision rather than changing history.
5. Give the reviewer `[Today's workspace](https://<PMO-frontend>/worksets/BOOK/documents/DOC)` with the actual frontend address and UUIDs, the current document version and the names of the designs. This URL opens the **current** reading view, not a pinned version or a preselected design. In PMO references that understand `rinto://`, `[Workspace prototype](rinto://draft_book/BOOK)` opens the book directory instead. Neither link grants access. Example handoff: “Open Today's workspace (saved v2), click A · Checklist and tick the box (0→1). Then click B · Board and click its card (moves to Done). Click A again (back to 0).”

## Repeat the end-to-end check in a disposable instance

1. Use the backend's [isolated dev pairing](dev/README.md) and the frontend's `deploy/sketchbook/README.md` for the PMO frontend and its separate local preview origin. Use the RINTO-110 implementation or later. Issue a test MCP token for the workset tools above, distinct from the token used by the web frontend, and connect the MCP client to the disposable backend's `/mcp`.
2. Write through MCP as in steps 1–3, not by pasting the draft into the browser. You can use the RINTO-108 acceptance draft from frontend `scripts/fixtures/workset-preview-demo.md` instead (A · 清单视图, B · 看板视图); it exercises the same behaviors. Read back the exact source and verify both the current version and the original revision. Resend a stale update and check that it is refused and does not change the current source.
3. Open the handed-off document URL with an authorized browser. Verify A's action, B's action and A's reset as above, in the same URL. Close and verify the preview disappears. Without the preview origin, verify that designs are disabled instead of running on the main site. Remove the disposable instance after testing; do not write a test draft in production.
