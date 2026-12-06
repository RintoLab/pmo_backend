"use strict";

const { randomUUID } = require("node:crypto");

const invalid = () => ({ toast: { type: "error", content: "无法核验此确认卡片。" } });
const unknown = () => ({ toast: { type: "warning", content: "未取得确认结果，请在知识库核对后重试。" } });

// Only the SDK's bot-authenticated WSClient supplies events. Stdin supplies
// replies, never Feishu events. Each delivery attempt at this hop is one-shot.
function bridge(appId, write, timeoutMs = 2200) {
  const pending = new Map();

  function handle(event) {
    const messageId = event?.context?.open_message_id;
    if (event?.app_id !== appId || event.action?.tag !== "button" ||
        typeof messageId !== "string" || !/^[\x21-\x7e]{1,256}$/.test(messageId)) {
      return invalid();
    }

    const id = randomUUID();
    const line = JSON.stringify({
      id,
      message_id: messageId,
      value: event.action.value ?? null,
      form_value: event.action.form_value ?? null,
    }) + "\n";
    if (Buffer.byteLength(line) > 65536) return invalid();
    if (pending.size >= 64) return unknown();

    return new Promise((resolve) => {
      const timer = setTimeout(() => finish(unknown()), timeoutMs);
      const finish = (result) => {
        clearTimeout(timer);
        pending.delete(id);
        resolve(result);
      };
      pending.set(id, finish);
      write(line);
    });
  }

  function reply(line) {
    let response;
    try {
      response = JSON.parse(line);
    } catch {
      return;
    }
    if (typeof response?.toast?.type === "string" && typeof response.toast.content === "string") {
      pending.get(response.id)?.({ toast: response.toast });
    }
  }

  return { handle, reply };
}

module.exports = { bridge };
