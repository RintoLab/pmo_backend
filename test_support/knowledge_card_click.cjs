// Isolated ExUnit fixture: only synthetic Feishu input; the REST call is real.
const { approvalHandler } = require("../apps/rinto_pmo/priv/notify/knowledge-approval.cjs");
const [port, message, action, form = "{}"] = process.argv.slice(2);
const app_id = "test-knowledge";
approvalHandler({ app_id, secret: "test-only-bot-secret", port: Number(port) })({
  app_id,
  context: { open_message_id: message },
  operator: { open_id: "test-clicker-not-the-recipient" },
  action: { tag: "button", value: JSON.parse(action), form_value: JSON.parse(form) },
}).then((result) => process.stdout.write(JSON.stringify(result)));
