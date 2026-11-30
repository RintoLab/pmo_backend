"use strict";

const readline = require("node:readline");
const input = readline.createInterface({ input: process.stdin, terminal: false });
const send = (message) => process.stdout.write(JSON.stringify(message) + "\n");
const fail = () => {
  send({ type: "error" });
  process.exitCode = 1;
  input.close();
};

input.once("close", () => process.exit(process.exitCode || 0));
process.on("unhandledRejection", fail);
process.on("uncaughtException", fail);

input.once("line", async (line) => {
  // Only protocol messages go to stdout. SDK diagnostics can include request
  // bodies or endpoints carrying credentials.
  const logger = { error() {}, warn() {}, info() {}, debug() {}, trace() {} };
  const lark = require("@larksuiteoapi/node-sdk");
  const { app_id, secret, brand } = JSON.parse(line);
  const client = new lark.WSClient({
    appId: app_id,
    appSecret: secret,
    domain: brand === "lark" ? lark.Domain.Lark : lark.Domain.Feishu,
    logger,
    onReady: () => send({ type: "ready" }),
    onError: fail,
  });
  const eventDispatcher = new lark.EventDispatcher({ logger }).register({
    "im.message.receive_v1": (event) => {
      if (event.message?.message_type !== "text") return;

      let code;
      try {
        code = JSON.parse(event.message.content).text;
      } catch {
        return;
      }
      if (typeof code !== "string" || code.length > 128) return;

      send({
        type: "message",
        event: {
          app_id: event.app_id,
          tenant_key: event.tenant_key,
          sender_tenant: event.sender?.tenant_key,
          open_id: event.sender?.sender_id?.open_id,
          sender_type: event.sender?.sender_type,
          chat_type: event.message.chat_type,
          code,
        },
      });
    },
  });
  await client.start({ eventDispatcher });
});
