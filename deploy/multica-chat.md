# PMO Multica chat — RINTO-45 v1.2

## Browser contract

See `openapi.yaml` for `/api/v1/chat/...`. All REST responses wrap the result in `data`; auth is the normal PMO actor token. Multica is the source of truth, and its identifiers are used unchanged. PMO refreshes its PostgreSQL actor directory at startup and every five minutes thereafter; opening the chat does not trigger a remote agent lookup. The local `/conversations` routes remain for document and proposal provenance; they are not a chat fallback.

1. Fetch `GET /chat/agents` and `GET /chat/sessions`. Display agent `name` and `description`; use `archived_at` to exclude archived agents from drafts while retaining their labels in established sessions. The session list uses Multica's default list and excludes archived sessions. Session detail and history remain readable by ID after archiving; archived sessions are read-only.
2. Opening a draft or selecting an agent is local only. On first send, `POST /chat/sessions` with `{agent_id}`. Retain the returned `id` before issuing `POST /chat/sessions/{id}/messages` with `{content, refs?, submission_id}`. `refs` accepts the existing composer objects (`type` + `id`). PMO replaces `reference#N` mentions with canonical `rinto://` links and includes any unmentioned page reference in that same message. These links are stored in Multica and can be parsed by existing PMO MCP tools.
3. Generate a UUID `submission_id` once per logical message. A failed send after create does not invalidate the session id. On an ambiguous result (e.g. timeout), read the list if create was ambiguous, or the history if send was ambiguous. When explicitly retrying the same send, keep the original session ID, submission ID and unchanged body/refs. Do not create a replacement, auto-retry a write, or assume a 201 means an assistant reply has finished.
4. `GET /chat/sessions/{id}/messages` returns the latest chronological page plus `has_more` and `next_cursor`. For an older page, send both `before_created_at` and `before_id` from that cursor verbatim (timestamps can carry nanoseconds). Use message `id` to merge pages and realtime updates, and `task_id` to associate provisional transcript with the final reply.

### Delete from the session list (RINTO-233)

Only after user confirmation, send `PATCH /api/v1/chat/sessions/{id}/archive` with JSON
`{"archived":true}` and the normal PMO actor token. PMO uses its own Multica
credential to archive, never to hard-delete. On `200`, `data` contains the same
session ID and `status: "archived"`; remove that session from the browser list.
On failure retain the row and offer retry. For an ambiguous result, a list
refresh can reconcile with Multica. PMO does not expose an unarchive action.

The Phoenix socket remains at `/socket` (WebSocket transport), using the **PMO** actor token as `params: {token}`. Join `chat:${id}`; the join reply is `{realtime: "ready" | "disconnected"}`. Subscribe before joining, process events on the channel only, and leave the channel on navigation. No Multica PAT or upstream URL goes to the browser.

| Channel event | Payload and handling |
|---|---|
| `snapshot` | `{history: ChatMessagePage, pending: {task_id,status,created_at?,text:[{seq,content}]} \| null}`. Sent after join/rejoin, upstream reconnect, or client `sync` push (`{}`). Merge canonical rows by `id`, retain older loaded pages, and replace the provisional transcript for that task with the snapshot. `text: null` means that transcript lookup failed; keep prior fragments and use `sync` to retry. `pending: null` removes provisional UI, not history. |
| `message` | A persisted `ChatMessage` (including sends from Multica). Upsert by `id` rather than adding a second row for a send receipt. |
| `text` | `{task_id,seq,content}`. For that run only, assemble in `seq` order and deduplicate by `(task_id, seq)`. Recovery and live delivery can overlap. Ignore fragments for a run already represented by its canonical assistant message. |
| `finished` | `{task_id, message: ChatMessage \| null}`. Upsert the assistant row and remove provisional text. Do **not** append `message.content` to the provisional text. If the row is absent, the following snapshot is authoritative. Failed/cancelled runs also trigger a snapshot. |
| `realtime` | `{status: "ready" \| "disconnected"}`. A disconnect is not completion or deletion. On browser channel error/reconnect wait for the new snapshot or push `sync`; don't resend a message because of transport state. |
| `sync_error` / `deleted` | `{error: string}`. A temporary sync error leaves existing history alone. `deleted` is terminal for that window; stop sending and refresh the list. Join failure carries the same error object. |

HTTP errors use `{error,message,details}`. Only `404 chat_session_not_found` means the session is missing. Other codes include `409 chat_archived` (read-only), `409 chat_conflict` (reconcile), `422 chat_invalid_request` / `chat_rejected`, `403 chat_forbidden`, `502 chat_unauthorized` (backend credential refused), `502 chat_unexpected_response`, `503 chat_not_configured` / `chat_unavailable`, and `504 chat_timeout`. A bare PMO `401` is the **PMO** actor authentication error, not a remote deletion.

## Chat image upload application (RINTO-151)

`POST /api/v1/chat/attachments/uploads` uses normal PMO actor authentication.
Send `{ "filename": "example.png", "content_type": "image/png" }`; both fields are
optional. Omit the declaration if the browser has no MIME type. Do not send a file
or byte count to PMO.
The `201` response has `Cache-Control: no-store` and the following `data` fields:

- `res_key`, `uri`: an opaque stable resource key and `rinto://attachment/<res_key>`.
  There is no suffix inferred from the filename. Do not reconstruct the reference
  from the storage URL.
- `upload`: `{method: "PUT", url, headers}`. PUT the raw `File` to this exact
  URL with the returned headers, with no PMO auth header or credentials and no
  multipart wrapper. PMO signs a recognized declared image type (PNG, JPEG, GIF,
  WebP) or uses `application/octet-stream` when no recognized type is declared.
  The declaration does not replace inspecting the actual format and dimensions.
- `upload_expires_at`: credential expiry; an unsuccessful PUT may be retried at
  the same key while it is valid. `bind_expires_at`: deadline for an unused
  application, separate from credential expiry. On an expired application start
  a new one and replace the local draft reference.

The private bucket's browser-facing endpoint must allow `PUT` from the PMO frontend
origin with the returned headers (CORS). The credential can replace the staging
object until it expires, but cannot access the final key. An upload alone does not
bind the resource or grant downloads. The browser can use a local `File` URL for
its draft preview. Do not log the signed URL, include it in message text, or use a
PMO-authenticated fetch wrapper for the PUT.

### Sending and previewing a chat image

1. Keep the generated `submission_id` and reference the draft attachment in the
   existing message composer (`refs[].type = "attachment"`, `refs[].id = res_key`,
   or a Markdown link/image whose destination is the returned stable URI). Only
   the canonical `rinto://attachment/…` destination is sent to Multica.
2. Send via `POST /api/v1/chat/sessions/:id/messages`; there is no separate bind call.
   PMO verifies the actual image format and pixel dimensions and commits all new
   attachments before calling Multica. A validation or binding error means PMO
   did not call Multica. A rejection or timeout after binding preserves the
   images, but is not a successful send. The `201` receipt, error responses and
   explicit retry behavior are the same as for other messages. The same bound
   resource key on a retry does not create another attachment.
3. Reload via `GET /api/v1/attachments/:res_key/content` as before, including
   historical bare UUIDs. No attachment status polling or upstream receipt is
   needed. Browser and Agent reads do not get a download before binding.

A private checked copy cannot be overwritten by a browser's staging credential.
An unused application still expires; an expired staging record for an already
bound image is removed without deleting the permanent object. Both behaviors
use the existing attachment cleanup worker. The old multipart upload endpoint
`POST /api/v1/attachments` has been removed; metadata and content GET URLs are
unchanged.

## Actor directory cutover (RINTO-85)

- Run migrations before starting the new release. The existing token's human profile keeps its ID. Old actor rows and foreign keys remain untouched for the later document-attribution migration; they are not directory entries or valid new assignees.
- Sync validates the full upstream snapshot before writing. A successful snapshot that omits a previously synced ID archives it locally for existing chats. An upstream error leaves the prior snapshot readable. A fresh installation may see an empty list until the first successful sync.
- New REST and MCP document proposals require the authoring Multica `agent_id`, which must be available in the synchronized directory. The installation token still authorizes requests; naming a directory ID supplies attribution, not a separate per-agent credential. For changes the owner writes directly, use the existing revision workflow. No migration or reassignment of historical authors is performed.

## Deployment and acceptance sequence

- Set `RINTO_MULTICA_CHAT_ORIGIN` to an HTTPS origin, `RINTO_MULTICA_CHAT_WORKSPACE_ID` to the intended workspace UUID, and `RINTO_MULTICA_CHAT_TOKEN` to the owner's `mul_` PAT in backend secret configuration only. Do not share or log it. For split API/UI origins, retain the existing `BROWSER_ORIGINS` configuration.
- For the **first** cutover, stop all old PMO instances/workers **before** running migrations and starting the new build. The deploy script refuses the transition while the old service is active. This prevents the old endpoints from enqueueing and old in-flight jobs from writing across the cutover. Migration `20261201115807` only cancels unfinished jobs of the four retired workers; it does not delete legacy chats, role settings, estimates, priorities, documents, or proposals. Rollback does not reactivate those jobs.
- Verify the backend and frontend code do not launch or call the old runtime or fall back to it. This is a source review; do not inspect or change installed runtimes. Verify manual task difficulty/three-point minutes and requirement priority via existing PATCH/GET, including independent nulls, invalid writes, priority inheritance and no AI job.
- In an authorized PMO test environment with a dedicated Multica test chat, verify first-send visibility, the reference to page A survives navigation to B and resolves through MCP, continuation on both clients, streaming and reconnection with exactly one final reply, and deletion versus service interruption. Test opening and discarding a draft and parallel chats with the same agent. Repeat after a Multica upgrade because this adapter uses v0.13.0 first-party endpoints rather than the stable integration API.
- After cross-client acceptance, separately review foreign keys and references, back up the affected data, and release the legacy data cleanup migration. Do not put that cleanup in the first cutover or touch Multica data.
