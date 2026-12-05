"use strict";

const { createHmac } = require("node:crypto");

const uuid = (value) =>
  typeof value === "string" && /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/.test(value);
const toast = (type, content) => ({ toast: { type, content } });
const invalid = () => toast("error", "无法核验此确认卡片。");
const unknown = () => toast("warning", "未取得确认结果，请在知识库核对后重试。");

function legacyTarget(value) {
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

function factTarget(value, form) {
  const { delivery_id, fact_id, revision_id, base_revision_id, action, token } = value;
  if (![delivery_id, fact_id, revision_id].every(uuid) ||
      typeof token !== "string" || !/^[0-9]{1,12}\.[a-f0-9]{64}$/.test(token)) return;

  const body = { revision_id };
  switch (action) {
    case "confirm":
      if (base_revision_id != null && !uuid(base_revision_id)) return;
      body.expected_current_revision_id = base_revision_id ?? null;
      break;
    case "reject":
      break;
    case "explorations":
      if (typeof form?.question !== "string" || !form.question.trim() ||
          Buffer.byteLength(form.question, "utf8") > 8192) {
        return { feedback: toast("error", "请填写非空调查问题（最多 8192 字节）。") };
      }
      // One request per original delivery, including lost replies and Feishu replays.
      body.request_id = `feishu-card:${delivery_id}`;
      body.question = form.question;
      break;
    default:
      return;
  }
  return { path: `/api/v1/facts/${fact_id}/${action}`, body };
}

function factResult(status, result, action) {
  if (status === 200) {
    if (action === "confirm" && result.status === "confirmed") return toast("success", "已审批通过此修订。");
    if (action === "confirm" && result.status === "already_confirmed") return toast("info", "此修订此前已通过，无需重复操作。");
    if (action === "reject" && result.status === "rejected") return toast("success", "此修订已拒绝。");
    if (action === "explorations" && uuid(result.exploration_request_id)) return toast("success", "已发起探索；仍可继续审批。");
  }
  if (result.error === "fact_card_expired") return toast("warning", "卡片授权已过期，请查看修订状态。");
  if (result.error === "request_id_conflict") return toast("warning", "此卡已发起探索，请查看修订状态。");
  if (status === 404 || status === 409) return toast("warning", "此修订已不可操作，请查看修订状态。");
  if (status === 401 || status === 403) return toast("error", "无法核验此卡片操作，请查看修订状态。");
  if (status === 422) return toast("error", "卡片提交内容无效，请核对后重试。");
  return toast("warning", "未取得操作结果，请查看修订状态后重试。");
}

// This handler belongs exclusively to the SDK's bot-authenticated WSClient. It
// is not an HTTP handler: matching an app_id in arbitrary JSON is not auth.
function approvalHandler({ app_id, secret, port }) {
  if (!app_id || !secret || !Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error("Invalid adapter configuration");
  }
  const key = createHmac("sha256", secret).update("pmo:feishu:knowledge-approval:v1").digest();
  const factKey = createHmac("sha256", secret).update("pmo:feishu:fact-card-callback:v1").digest();
  return async (event) => {
    const message = event?.context?.open_message_id;
    if (event?.app_id !== app_id || event.action?.tag !== "button" ||
        typeof message !== "string" || !/^[\x21-\x7e]{1,256}$/.test(message)) {
      return invalid();
    }
    const value = event.action.value;
    const fact = value?.kind === "fact_card_action";
    const request = fact ? factTarget(value, event.action.form_value) : legacyTarget(value);
    if (!request) return invalid();
    if (request.feedback) return request.feedback;

    const timestamp = String(Math.floor(Date.now() / 1000));
    const scope = [value.delivery_id, message, timestamp];
    if (fact) scope.push(value.token);
    const proof = createHmac("sha256", fact ? factKey : key)
      .update(JSON.stringify(scope))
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
          ...(fact ? { "X-Rinto-Fact-Card-Token": value.token } : {}),
        },
        body: JSON.stringify(request.body),
        redirect: "error",
        signal: AbortSignal.timeout(2200), // leave time for the WS acknowledgement
      });
      if (fact) {
        const result = await response.json();
        return factResult(response.status, result, value.action);
      }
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
      return fact ? factResult(0, {}, value.action) : unknown();
    }
  };
}

module.exports = { approvalHandler };
