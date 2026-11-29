export const GUEST_STORAGE = "nuri.web.guest-chat.v1";
export const GUEST_CONSENT_VERSION = 1;
export const MAX_GUEST_QUESTION = 300;
const RETENTION_MS = 30 * 86400_000;
const DISPLAY_LIMIT = 60;

export const guestWebEnabled = process.env.EXPO_PUBLIC_WEB_GUEST_CHAT_ENABLED === "1";
export type GuestLocale = "en" | "zh-CN" | "zh-TW";
export type GuestMessage = { role: "user" | "assistant"; text: string };
export type GuestChatState = { savedAt: number; consent: boolean; age: number | null; messages: GuestMessage[] };
type GuestStorage = Pick<Storage, "getItem" | "setItem" | "removeItem">;

export function emptyGuestChat(now = Date.now()): GuestChatState {
  return { savedAt: now, consent: false, age: null, messages: [] };
}

function local(): GuestStorage | undefined {
  try { return typeof window === "undefined" ? undefined : window.localStorage; }
  catch { return undefined; }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object";
}

export function readGuestChat(store = local(), now = Date.now()): GuestChatState {
  try {
    const raw = store?.getItem(GUEST_STORAGE);
    if (!raw) return emptyGuestChat(now);
    const value: unknown = JSON.parse(raw);
    if (!isRecord(value) || typeof value.savedAt !== "number" || value.savedAt > now || now - value.savedAt >= RETENTION_MS || value.consent !== true) {
      store?.removeItem(GUEST_STORAGE);
      return emptyGuestChat(now);
    }
    const age = typeof value.age === "number" && Number.isInteger(value.age) && value.age >= 0 && value.age <= 216 ? value.age : null;
    const messages = Array.isArray(value.messages) ? value.messages.slice(-DISPLAY_LIMIT).flatMap((m: unknown): GuestMessage[] => (
      isRecord(m) && (m.role === "user" || m.role === "assistant") && typeof m.text === "string" && m.text.trim()
        ? [{ role: m.role, text: m.text.slice(0, 2_000) }] : []
    )) : [];
    return { savedAt: value.savedAt, consent: true, age, messages };
  } catch { return emptyGuestChat(now); }
}

export function saveGuestChat(state: GuestChatState, store = local(), now = Date.now()): GuestChatState {
  const record = { ...state, savedAt: now, messages: state.messages.slice(-DISPLAY_LIMIT) };
  try { if (record.consent) store?.setItem(GUEST_STORAGE, JSON.stringify(record)); }
  catch { /* Browsers that block storage can still chat during the session. */ }
  return record;
}

export function clearGuestChat(store = local()): GuestChatState {
  try { store?.removeItem(GUEST_STORAGE); } catch { /* No local storage access. */ }
  return emptyGuestChat();
}

export function guestPayload(state: GuestChatState, locale: GuestLocale, text: string) {
  return { consent_version: GUEST_CONSENT_VERSION, locale, age_months: state.age,
    history: state.messages.slice(-8).map(({ role, text }) => ({ role, text: text.slice(0, 600) })), text };
}

export const guestStrings = {
  en: {
    entry: "Continue as a guest", title: "Nuri · Guest chat", login: "Log in", register: "Create an account",
    opening: "Hi, I’m Nuri. Roughly how old is your child, and what’s on your mind today? You can skip the age if you’d like.",
    disclosure: "Guest chat is for adult caregivers. Nuri uses OpenAI to answer, sending your message, recent chat context and any age you share. You can resume on this browser for 30 days after your last chat. It won’t transfer to an account automatically. Please leave out names, exact birthdays and contact details.",
    consent: "Agree and start chatting", age: "Age in months (optional)", editAge: "Edit age", apply: "Save", ageError: "Enter a whole number from 0 to 216, or leave it blank.",
    remove: "Clear guest chat", confirm: "Clear this browser’s guest chat? This doesn’t reset today’s allowance.", cancel: "Cancel",
    placeholder: "Message Nuri…", send: "Send", waiting: "Nuri is replying…", quota: "Today’s guest allowance is used up. Log in to keep chatting, or try again tomorrow (UTC).",
    tooLong: "Try a shorter message.", unavailable: "Guest chat is temporarily unavailable. Please try again later.",
  },
  "zh-CN": {
    entry: "以访客身份体验", title: "Nuri · 访客聊天", login: "登录", register: "注册",
    opening: "你好，我是 Nuri。你的孩子大概多大了？今天想聊聊什么？不想填写年龄也可以。",
    disclosure: "访客聊天仅供成年照护者使用。Nuri 会把你的问题、必要的近期对话和你提供的月龄发送给 OpenAI 生成回答。最后一次聊天后 30 天内，可在本浏览器接着聊，不会自动并入账号。请不要分享姓名、完整生日或联系方式。",
    consent: "同意并开始聊天", age: "月龄（选填）", editAge: "修改月龄", apply: "保存", ageError: "请输入 0 到 216 之间的整数，也可以留空。",
    remove: "清除访客聊天", confirm: "清除这个浏览器里的访客聊天？这不会重置今天的额度。", cancel: "取消",
    placeholder: "和 Nuri 聊聊…", send: "发送", waiting: "Nuri 正在回复…", quota: "今天的访客额度已用完。登录后可以继续，也可以等到明天（UTC）再试。",
    tooLong: "请把问题写短一点。", unavailable: "访客聊天暂时不可用，请稍后再试。",
  },
  "zh-TW": {
    entry: "以訪客身分體驗", title: "Nuri · 訪客聊天", login: "登入", register: "註冊",
    opening: "你好，我是 Nuri。你的孩子大概多大了？今天想聊聊什麼？不想填寫年齡也可以。",
    disclosure: "訪客聊天僅供成年照顧者使用。Nuri 會把你的問題、必要的近期對話和你提供的月齡傳送給 OpenAI 生成回答。最後一次聊天後 30 天內，可在本瀏覽器接著聊，不會自動併入帳號。請不要分享姓名、完整生日或聯絡方式。",
    consent: "同意並開始聊天", age: "月齡（選填）", editAge: "修改月齡", apply: "儲存", ageError: "請輸入 0 到 216 之間的整數，也可以留空。",
    remove: "清除訪客聊天", confirm: "清除這個瀏覽器裡的訪客聊天？這不會重設今天的額度。", cancel: "取消",
    placeholder: "和 Nuri 聊聊…", send: "傳送", waiting: "Nuri 正在回覆…", quota: "今天的訪客額度已用完。登入後可以繼續，也可以等到明天（UTC）再試。",
    tooLong: "請把問題寫短一點。", unavailable: "訪客聊天暫時無法使用，請稍後再試。",
  },
} satisfies Record<GuestLocale, Record<string, string>>;

export function guestLocale(locale: string): GuestLocale {
  return locale === "zh-TW" || locale === "zh-Hant" ? "zh-TW" : locale.toLowerCase().startsWith("zh") ? "zh-CN" : "en";
}
