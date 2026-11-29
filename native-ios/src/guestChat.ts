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

/** Only remember an explicit age-only reply; the conversation itself can contain broader context. */
export function guestAgeFromAnswer(text: string): number | null {
  const answer = text.trim().replace(/[.!。！]$/, "");
  const chinese = answer.match(/^(?:(?:我的)?(?:孩子|宝宝|寶寶)(?:现在|現在)?(?:是)?\s*)?(\d{1,3})\s*(个月|個月|月龄|月齡|岁|歲)(?:大)?$/);
  const english = answer.match(/^(?:(?:my (?:child|toddler|baby)|she|he) is\s+)?(\d{1,3})\s*(months?|years?)(?:\s+old)?$/i);
  const match = chinese ?? english;
  if (!match) return null;
  const months = Number(match[1]) * (/^(岁|歲|years?)$/i.test(match[2]) ? 12 : 1);
  return months <= 216 ? months : null;
}

export const guestStrings = {
  en: {
    entry: "Continue as a guest", login: "Log in", register: "Create an account",
    opening: "Hi, I’m Nuri. Roughly how old is your child, and what’s on your mind today? You can skip the age if you’d like.",
    disclosure: "Guest chat is for adult caregivers. Nuri uses OpenAI to answer, sending your message, recent chat context and any age you share. You can resume on this browser for 30 days after your last chat. It won’t transfer to an account automatically. Please leave out names, exact birthdays and contact details.",
    consent: "Agree and send", consentTitle: "AI chat permission", options: "Chat options", copied: "Copied",
    limitTitle: "Continue with your Nuri account", limitDetail: "Log in or create an account to use voice, media and other full chat features.",
    remove: "Clear guest chat", confirm: "Clear this browser’s guest chat? This doesn’t reset today’s allowance.", cancel: "Cancel",
    quota: "Today’s guest allowance is used up. Log in to keep chatting, or try again tomorrow (UTC).",
    tooLong: "Try a shorter message.", unavailable: "Guest chat is temporarily unavailable. Please try again later.",
  },
  "zh-CN": {
    entry: "以访客身份体验", login: "登录", register: "注册",
    opening: "你好，我是 Nuri。你的孩子大概多大了？今天想聊聊什么？不想填写年龄也可以。",
    disclosure: "访客聊天仅供成年照护者使用。Nuri 会把你的问题、必要的近期对话和你提供的月龄发送给 OpenAI 生成回答。最后一次聊天后 30 天内，可在本浏览器接着聊，不会自动并入账号。请不要分享姓名、完整生日或联系方式。",
    consent: "同意并发送", consentTitle: "AI 聊天使用许可", options: "聊天选项", copied: "已复制",
    limitTitle: "登录 Nuri 继续体验", limitDetail: "登录或注册后，就能使用语音、照片等完整的聊天功能。",
    remove: "清除访客聊天", confirm: "清除这个浏览器里的访客聊天？这不会重置今天的额度。", cancel: "取消",
    quota: "今天的访客额度已用完。登录后可以继续，也可以等到明天（UTC）再试。",
    tooLong: "请把问题写短一点。", unavailable: "访客聊天暂时不可用，请稍后再试。",
  },
  "zh-TW": {
    entry: "以訪客身分體驗", login: "登入", register: "註冊",
    opening: "你好，我是 Nuri。你的孩子大概多大了？今天想聊聊什麼？不想填寫年齡也可以。",
    disclosure: "訪客聊天僅供成年照顧者使用。Nuri 會把你的問題、必要的近期對話和你提供的月齡傳送給 OpenAI 生成回答。最後一次聊天後 30 天內，可在本瀏覽器接著聊，不會自動併入帳號。請不要分享姓名、完整生日或聯絡方式。",
    consent: "同意並傳送", consentTitle: "AI 聊天使用許可", options: "聊天選項", copied: "已複製",
    limitTitle: "登入 Nuri 繼續體驗", limitDetail: "登入或註冊後，就能使用語音、照片等完整的聊天功能。",
    remove: "清除訪客聊天", confirm: "清除這個瀏覽器裡的訪客聊天？這不會重設今天的額度。", cancel: "取消",
    quota: "今天的訪客額度已用完。登入後可以繼續，也可以等到明天（UTC）再試。",
    tooLong: "請把問題寫短一點。", unavailable: "訪客聊天暫時無法使用，請稍後再試。",
  },
} satisfies Record<GuestLocale, Record<string, string>>;

export function guestLocale(locale: string): GuestLocale {
  return locale === "zh-TW" || locale === "zh-Hant" ? "zh-TW" : locale.toLowerCase().startsWith("zh") ? "zh-CN" : "en";
}
