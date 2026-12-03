"use strict";

const { test } = require("node:test");
const assert = require("node:assert/strict");
const { once } = require("node:events");
const http = require("node:http");
const { randomUUID } = require("node:crypto");
const { dispatcher } = require("../apps/rinto_pmo/priv/notify/approval-listener.cjs");

async function fixture(t) {
  const requests = [];
  let reply = { status: 200, body: { status: "confirmed" } };
  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    requests.push({ path: req.url, body: JSON.parse(Buffer.concat(chunks)), headers: req.headers });
    if (reply.waitForTimeout) return;
    res.writeHead(reply.status, reply.headers || {});
    res.end(JSON.stringify(reply.body));
  }).listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => new Promise(resolve => server.close(resolve)));
  const app_id = "fake-app";
  const port = server.address().port;
  const sdk = dispatcher({ app_id, secret: "isolated-secret", port });
  const click = (value, { message = "om_original", app = app_id, tag = "button", event_type = "card.action.trigger" } = {}) =>
    // Model the authenticated SDK WS transport, not a public JSON callback.
    sdk.invoke({ schema: "2.0", header: { app_id: app, event_type }, event: {
      context: { open_message_id: message }, action: { tag, value },
    } }, { needCheck: false });
  return { click, requests, respond(value) { reply = value; } };
}

const habit = () => ({ kind: "knowledge_confirm", operation: "habit_confirm", delivery_id: randomUUID(),
  params: { id: randomUUID(), expected_content_seq: 7 } });

test("pinned SDK dispatches only card buttons for this bot, original message and legal target", async t => {
  const { click, requests } = await fixture(t);
  const value = habit();
  for (const [v, opts] of [
    [value, { app: "other-app" }], [value, { tag: "select_static" }],
    [{ ...value, message_id: "claimed" }, { message: "" }],
    [{ ...value, operation: "other_action" }], [{ ...value, kind: "other_kind" }],
    [{ ...value, delivery_id: "invalid" }], [{ ...value, params: { ...value.params, id: "other" } }],
    [{ ...value, params: { id: value.params.id, expected_content_seq: 0 } }],
    [{ ...value, params: { ...value.params, extra: true } }],
    [{ ...value, operation: "fact_confirm", params: { id: value.params.id, revision_id: randomUUID() } }],
  ]) assert.equal((await click(v, opts)).toast.type, "error");
  await click(value, { event_type: "im.message.receive_v1" });
  assert.equal(requests.length, 0);

  const id = value.params.id;
  for (const [operation, route, body] of [
    ["habit_confirm", "habits", { expected_content_seq: 7 }],
    ["skill_confirm", "skills", { expected_content_seq: 8 }],
    ["fact_confirm", "facts", { revision_id: randomUUID(), expected_current_revision_id: null }],
    ["fact_confirm", "facts", { revision_id: randomUUID(), expected_current_revision_id: randomUUID() }],
  ]) {
    const before = requests.length;
    const result = await click({ ...value, operation, message_id: "ignore-this", params: { id, ...body } });
    assert.equal(result.toast.type, "success");
    assert.equal(requests.length, before + 1);
    const request = requests.at(-1);
    assert.equal(request.path, `/api/v1/${route}/${id}/confirm`);
    assert.deepEqual(request.body, body);
    assert.equal(request.headers["x-rinto-approval-message"], "om_original");
    assert.equal(request.headers["x-rinto-approval-delivery"], value.delivery_id);
    assert.match(request.headers["x-rinto-approval-signature"], /^[0-9a-f]{64}$/);
    assert.equal(request.headers.authorization, undefined);
  }
});

test("REST failures, stale versions and unrecognised results never imply approval or echo details", async t => {
  const { click, requests, respond } = await fixture(t);
  const value = habit();
  for (const [status, bodyStatus, type] of [[409, null, "warning"], [403, null, "error"],
    [200, "already_confirmed", "info"], [200, "other", "warning"], [503, null, "warning"], [307, null, "warning"]]) {
    respond({ status, body: { status: bodyStatus, message: "private-detail" }, headers: { location: "/unexpected" } });
    const before = requests.length;
    const result = await click(value);
    assert.equal(requests.length, before + 1); // no follow, retry or lookup of a newer version
    assert.equal(result.toast.type, type);
    assert.doesNotMatch(JSON.stringify(result), /private-detail|isolated-secret/);
  }
  respond({ waitForTimeout: true });
  const before = requests.length;
  const { toast } = await click(value);
  assert.equal(requests.length, before + 1);
  assert.match(toast.content, /未取得确认结果/);
});
