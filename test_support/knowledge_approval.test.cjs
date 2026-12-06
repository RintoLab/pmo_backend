"use strict";

const { test } = require("node:test");
const assert = require("node:assert/strict");
const { PassThrough } = require("node:stream");
const readline = require("node:readline");
const { bridge } = require("../apps/rinto_pmo/priv/notify/knowledge-approval.cjs");
const { listen } = require("../apps/rinto_pmo/priv/notify/approval-listener.cjs");

const config = { app_id: "fake-app", secret: "isolated-secret", brand: "lark" };
const value = { kind: "fact_card_action", action: "explorations", delivery_id: "delivery" };
const payload = (value, form_value) => ({
  app_id: config.app_id,
  context: { open_message_id: "om_original" },
  action: { tag: "button", value, form_value },
});
const toast = (content, type = "success") => ({ type, content });

test("stdin configures the pinned SDK dispatcher and correlates JSON-line replies", async t => {
  const input = new PassThrough();
  const lines = readline.createInterface({ input, terminal: false });
  t.after(() => lines.close());

  const output = [];
  let sdk;
  listen(lines, line => output.push(line), (parsed, dispatcher) => {
    assert.deepEqual(parsed, config);
    sdk = dispatcher;
  });
  input.write(JSON.stringify(config) + "\n");
  assert.ok(sdk);
  const click = ({ app_id, ...event }, event_type = "card.action.trigger") => sdk.invoke({
    schema: "2.0", header: { app_id, event_type }, event,
  }, { needCheck: false });

  const fact = payload({ ...value, message_id: "self-reported", token: "historical" },
    { question: "Where?\nWhy?" });
  for (const event of [
    { ...fact, app_id: "other-app" },
    { ...fact, action: { ...fact.action, tag: "select_static" } },
    { ...fact, context: {} },
  ]) assert.equal((await click(event)).toast.type, "error");
  await click(fact, "im.message.receive_v1");
  assert.equal(output.length, 0);

  const oldCard = payload({ kind: "knowledge_confirm", operation: "habit_confirm",
    delivery_id: "habit-delivery", params: { id: "habit", expected_content_seq: 7 } });
  const first = click(fact);
  const second = click(oldCard);
  await new Promise(resolve => setImmediate(resolve));

  assert.equal(output.length, 2);
  for (const line of output) {
    assert.equal(line.split("\n").length, 2);
    assert.doesNotMatch(line, /isolated-secret/);
  }
  const [a, b] = output.map(JSON.parse);
  assert.notEqual(a.id, b.id);
  assert.deepEqual(a, {
    id: a.id, message_id: "om_original", value: fact.action.value, form_value: fact.action.form_value,
  });
  assert.deepEqual(b, {
    id: b.id, message_id: "om_original", value: oldCard.action.value, form_value: null,
  });

  input.write("not-json\n");
  input.write(JSON.stringify({ id: "not-pending", toast: toast("do not use") }) + "\n");
  input.write(JSON.stringify({ id: b.id, toast: toast("second", "info") }) + "\n");
  input.write(JSON.stringify({ id: a.id, toast: toast("first") }) + "\n");
  assert.deepEqual(await first, { toast: toast("first") });
  assert.deepEqual(await second, { toast: toast("second", "info") });
});

test("a missing reply is ambiguous, is not retried, and late replies cannot settle another click", async () => {
  const output = [];
  const sidecar = bridge(config.app_id, line => output.push(JSON.parse(line)), 25);
  const result = await sidecar.handle(payload(value));
  assert.equal(result.toast.type, "warning");
  assert.match(result.toast.content, /未取得确认结果/);
  assert.equal(output.length, 1);

  const next = sidecar.handle(payload(value));
  sidecar.reply(JSON.stringify({ id: output[0].id, toast: toast("too late") }));
  sidecar.reply(JSON.stringify({ id: output[1].id, toast: toast("fresh") }));
  assert.deepEqual(await next, { toast: toast("fresh") });
});

test("oversized callbacks never write protocol fragments", () => {
  const sidecar = bridge(config.app_id, () => assert.fail("unexpected write"));
  assert.equal(sidecar.handle(payload(value, { question: "x".repeat(65536) })).toast.type, "error");
});
