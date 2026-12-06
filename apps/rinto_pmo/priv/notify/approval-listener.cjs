"use strict";

const readline = require("node:readline");
const { bridge } = require("./knowledge-approval.cjs");
const logger = { error() {}, warn() {}, info() {}, debug() {}, trace() {} };

function dispatcher(handle) {
  const { EventDispatcher } = require("@larksuiteoapi/node-sdk");
  return new EventDispatcher({ logger }).register({ "card.action.trigger": handle });
}

function listen(input, write, connect) {
  input.once("line", (line) => {
    const { app_id, secret, brand } = JSON.parse(line);
    if (typeof app_id !== "string" || !app_id || typeof secret !== "string" || !secret ||
        !["feishu", "lark"].includes(brand)) {
      throw new Error("Invalid listener configuration");
    }
    const { handle, reply } = bridge(app_id, write);
    input.on("line", reply);
    return connect({ app_id, secret, brand }, dispatcher(handle));
  });
}

if (require.main === module) {
  const input = readline.createInterface({ input: process.stdin, terminal: false, crlfDelay: Infinity });
  const fail = () => process.exit(1); // SDK errors may contain secrets
  process.on("uncaughtException", fail);
  process.on("unhandledRejection", fail);
  input.once("close", () => process.exit(0));

  listen(input, (line) => process.stdout.write(line), async (config, eventDispatcher) => {
    const { WSClient, Domain } = require("@larksuiteoapi/node-sdk");
    const startup = setTimeout(fail, 8000);
    const client = new WSClient({
      appId: config.app_id,
      appSecret: config.secret,
      domain: config.brand === "lark" ? Domain.Lark : Domain.Feishu,
      logger,
      onReady: () => clearTimeout(startup),
      // Defer reconnection to OTP, which re-reads bot eligibility first.
      onReconnecting: fail,
      onError: fail,
    });
    await client.start({ eventDispatcher });
  });
}

module.exports = { listen };
