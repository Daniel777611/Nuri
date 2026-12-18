import { conversationDocx } from "./ConversationDocx";

export type ConversationScope = {
  headers: Record<string, string>;
  backend: string;
  userId: string;
  day?: string;
  tz: string;
};
export type ConversationMessage = {
  id: string;
  session_id: string;
  created_at: string;
  role: "user" | "ai";
  text: string;
  rating: "like" | "dislike" | null;
  image_available: boolean;
};
export type ConversationPage = { items: ConversationMessage[]; total: number; page: number };
export type NumberedPage = ConversationPage & { snapshot: string; page_size: number };
export type ExportFormat = "docx" | "txt";

export function conversationParams({ userId, day, tz }: Pick<ConversationScope, "userId" | "day" | "tz">) {
  const params = new URLSearchParams({ user_id: userId, timeline: "true" });
  if (day) {
    params.set("day", day);
    params.set("tz", tz);
  }
  return params;
}

const BATCH_SIZE = 200;
const incomplete = "对话记录不完整或已变化，请重新打开后导出。";
export class ConversationExportError extends Error {}

function localTimestamp(formatter: Intl.DateTimeFormat, time: number) {
  const parts = Object.fromEntries(formatter.formatToParts(time).map(({ type, value }) => [type, value]));
  return parts.year + "-" + parts.month + "-" + parts.day + " " + parts.hour + ":" + parts.minute + ":" + parts.second;
}

// Numbered views supply their existing snapshot. The cursor-based “全部” view
// has no snapshot of its own, so its first numbered export page establishes one.
export async function createConversationExport(
  scope: ConversationScope,
  format: ExportFormat,
  expected: { total: number; snapshot?: string },
  signal: AbortSignal,
  onProgress: (loaded: number) => void,
  request: typeof fetch = fetch,
) {
  const { total } = expected;
  let { snapshot } = expected;
  if (!Number.isSafeInteger(total) || total <= 0) throw new ConversationExportError(incomplete);
  const params = conversationParams(scope);
  params.set("page_size", String(BATCH_SIZE));
  const clock = new Intl.DateTimeFormat("en-CA", {
    timeZone: scope.tz, hourCycle: "h23", year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", second: "2-digit",
  });
  const seen = new Set<string>();
  const messages: { time: number; label: string; body: string }[] = [];
  for (let page = 1; page <= Math.ceil(total / BATCH_SIZE); page++) {
    signal.throwIfAborted();
    params.set("page", String(page));
    if (snapshot) params.set("snapshot", snapshot);
    const response = await request(scope.backend + "/admin/usage/conversations?" + params, {
      headers: scope.headers, signal, cache: "no-store",
    });
    if (response.status === 403) throw new ConversationExportError("当前无权查看此对话，无法导出。");
    if (!response.ok) throw new ConversationExportError("读取对话失败，请重试。");
    const data: NumberedPage = await response.json();
    signal.throwIfAborted();
    if (!data || data.page !== page || data.page_size !== BATCH_SIZE || data.total !== total ||
        typeof data.snapshot !== "string" || !Number.isFinite(Date.parse(data.snapshot)) ||
        (snapshot !== undefined && data.snapshot !== snapshot) || !Array.isArray(data.items) ||
        data.items.length !== Math.min(BATCH_SIZE, total - messages.length)) {
      throw new ConversationExportError(incomplete);
    }
    snapshot = data.snapshot;
    for (const item of data.items) {
      if (!item || typeof item.id !== "string" || !item.id || seen.has(item.id) ||
          (item.role !== "user" && item.role !== "ai") || typeof item.text !== "string" ||
          typeof item.image_available !== "boolean" || typeof item.created_at !== "string" ||
          !Number.isFinite(Date.parse(item.created_at))) {
        throw new ConversationExportError(incomplete);
      }
      seen.add(item.id);
      const time = Date.parse(item.created_at);
      const stamp = localTimestamp(clock, time);
      if (scope.day && stamp.slice(0, 10) !== scope.day) throw new ConversationExportError(incomplete);
      const label = (item.role === "user" ? "家长" : "Nuri") + " · " + stamp;
      const text = item.text.replace(/\r\n?/g, "\n");
      const body = item.image_available ? (text ? text + "\n" : "") + "[图片]" : text;
      messages.push({ time, label, body });
    }
    onProgress(messages.length);
  }
  signal.throwIfAborted();
  // The API orders by created_at DESC, id DESC. Reverse first to preserve its
  // sub-millisecond ordering for timestamps that JS represents as equal.
  messages.reverse().sort((a, b) => a.time - b.time);
  const heading = "Nuri 对话记录";
  const summary = "范围：" + (scope.day ?? "全部对话") + "    时区：" + scope.tz + "    共 " + total + " 条";
  const filename = "Nuri-对话记录-" + (scope.day ?? "全部") + "." + format;
  const blob = format === "docx"
    ? conversationDocx(heading, summary, messages)
    : new Blob(["\uFEFF", heading, "\n", summary, "\n\n",
      messages.map(({ label, body }) => label + "\n" + body).join("\n\n"), "\n"],
    { type: "text/plain;charset=utf-8" });
  return { filename, blob };
}
