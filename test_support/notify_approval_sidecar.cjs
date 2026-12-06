"use strict";

// Isolated fixture: synthetic SDK events on a private Unix socket; the actual
// bridge exchanges callback and toast lines with the supervised OSProcess.
const net = require("node:net");
const readline = require("node:readline");
const { bridge } = require("../apps/rinto_pmo/priv/notify/knowledge-approval.cjs");
const stdin = readline.createInterface({ input: process.stdin, terminal: false });

stdin.once("line", line => {
  const config = JSON.parse(line);
  const socket = net.createConnection(config.app_id, () => socket.write(line + "\n"));
  const events = readline.createInterface({ input: socket, terminal: false });
  const sidecar = bridge(config.app_id, line => process.stdout.write(line));
  stdin.on("line", sidecar.reply);
  events.on("line", async line => {
    const event = JSON.parse(line);
    const result = await sidecar.handle({ ...event, app_id: config.app_id });
    socket.write(JSON.stringify({ ...result, action: event.action.value.action }) + "\n");
  });
});
