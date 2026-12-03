"use strict";

const { createHmac } = require("node:crypto");

const uuid = (value) =>
  typeof value === "string" && /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/.test(value);
const toast = (type, content) => ({ toast: { type, content } });
const invalid = () => toast("error", "无法核验此确认卡片。");
const unknown = () => toast("warning", "未取得确认结果，请在知识库核对后重试。");

function target(value) {
  if (value?.kind !== "knowledge_confirm" || !uuid(value.delivery_id)) return;
  const params = value.params;
  if (!uuid(params?.id)) return;
  const { id, ...body } = params;
  let resource;
  switch (value.operation) {
    case "habit_confirm":
    case "skill_confirm":
      if (Object.keys(body).length !== 1 || !Number.isSafeInteger(body.expected_content_seq) ||
          body.expected_content_seq < 1) return;
      resource = value.operation === "habit_confirm" ? "habits" : "skills";
      break;
    case "fact_confirm":
      if (Object.keys(body).length !== 2 || !uuid(body.revision_id) ||
          !(body.expected_current_revision_id === null || uuid(body.expected_current_revision_id))) return;
      resource = "facts";
      break;
    default:
      return;
  }
  return { path: `/api/v1/${resource}/${id}/confirm`, body };
}

// This handler belongs exclusively to the SDK's bot-authenticated WSClient. It
// is not an HTTP handler: matching an app_id in arbitrary JSON is not auth.
function approvalHandler({ app_id, secret, port }) {
  if (!app_id || !secret || !Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error("Invalid adapter configuration");
  }
  const key = createHmac("sha256", secret).update("pmo:feishu:knowledge-approval:v1").digest();
  return async (event) => {
    const message = event?.context?.open_message_id;
    const value = event?.action?.value;
    const request = target(value);
    if (event?.app_id !== app_id || event.action?.tag !== "button" || !request ||
        typeof message !== "string" || !/^[\x21-\x7e]{1,256}$/.test(message)) {
      return invalid();
    }

    const timestamp = String(Math.floor(Date.now() / 1000));
    const proof = createHmac("sha256", key)
      .update(JSON.stringify([value.delivery_id, message, timestamp]))
      .digest("hex");
    try {
      const response = await fetch(`http://127.0.0.1:${port}${request.path}`, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Rinto-Approval-Delivery": value.delivery_id,
          "X-Rinto-Approval-Message": message,
          "X-Rinto-Approval-Timestamp": timestamp,
          "X-Rinto-Approval-Signature": proof,
        },
        body: JSON.stringify(request.body),
        redirect: "error",
        signal: AbortSignal.timeout(2200), // leave time for the WS acknowledgement
      });
      if (response.status !== 200) {
        await response.body?.cancel();
        if (response.status === 401 || response.status === 403) return invalid();
        if (response.status === 409) return toast("warning", "此版本无法确认，请刷新知识库后重新核对。");
        return unknown();
      }
      switch ((await response.json()).status) {
        case "confirmed": return toast("success", "已确认此版本。");
        case "already_confirmed": return toast("info", "此版本此前已确认，无需重复操作。");
        default: return unknown();
      }
    } catch {
      // Timeout is ambiguous: the PMO transaction may already have committed.
      return unknown();
    }
  };
}

module.exports = { approvalHandler };
