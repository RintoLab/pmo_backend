"use strict";

const net = require("node:net");
const readline = require("node:readline");
const stdin = readline.createInterface({ input: process.stdin, terminal: false });

stdin.once("line", line => {
  const config = JSON.parse(line);
  const socket = net.createConnection(config.app_id, () => {
    socket.write(line + "\n");
    process.stdout.write('{"type":"ready"}\n');
  });
});
