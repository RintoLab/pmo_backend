"use strict";

const readline = require("node:readline");
const { approvalHandler } = require("./knowledge-approval.cjs");
const logger = { error() {}, warn() {}, info() {}, debug() {}, trace() {} };

function dispatcher(config) {
  const { EventDispatcher } = require("@larksuiteoapi/node-sdk");
  return new EventDispatcher({ logger }).register({
    "card.action.trigger": approvalHandler(config),
  });
}

if (require.main === module) {
  // As in the binding helper, the private parent port owns both credentials
  // and lifetime. Never read callback events from stdin or expose an HTTP hook.
  const input = readline.createInterface({ input: process.stdin, terminal: false });
  const fail = () => process.exit(1); // SDK errors may contain secrets
  process.on("uncaughtException", fail);
  process.on("unhandledRejection", fail);
  input.once("close", () => process.exit(0));
  input.once("line", async (line) => {
    const config = JSON.parse(line);
    const { WSClient, Domain } = require("@larksuiteoapi/node-sdk");
    const eventDispatcher = dispatcher(config);
    const client = new WSClient({
      appId: config.app_id,
      appSecret: config.secret,
      domain: config.brand === "lark" ? Domain.Lark : Domain.Feishu,
      logger,
      onReady: () => process.stdout.write("ready\n"),
      onError: fail,
    });
    await client.start({ eventDispatcher });
  });
}

module.exports = { dispatcher };
