// Isolated ExUnit fixture: only synthetic Feishu input; the REST call is real.
const { approvalHandler } = require("../apps/rinto_pmo/priv/notify/knowledge-approval.cjs");
const [port, message, action] = process.argv.slice(2);
const app_id = "test-knowledge";
approvalHandler({ app_id, secret: "test-only-bot-secret", port: Number(port) })({
  app_id,
  context: { open_message_id: message },
  action: { tag: "button", value: JSON.parse(action) },
}).then((result) => process.stdout.write(JSON.stringify(result)));
