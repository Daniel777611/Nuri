import { Platform } from "react-native";
import { aiConsent, auth } from "./api";
import { AI_CONSENT_VERSION, type AIConsentState } from "./aiConsent";
import { getSessionGeneration, subscribeSessionBoundary } from "./sessionBoundary";
import { API } from "./theme";

const host = "https://nuri-git-testing-backend-alpha-ordashtech.vercel.app";
const voice = "anna_su";
const consent = "elevenlabs-v1";
export const webAnnaAvailable = Platform.OS === "web" && typeof window !== "undefined"
  && window.location.origin === host && (API === "/api" || API === host + "/api")
  && process.env.EXPO_PUBLIC_PREVIEW_MODE !== "1" && typeof AudioContext !== "undefined";

export type AnnaRequest =
  | { kind: "preview"; locale: string }
  | { kind: "reply"; session: string; message: string }
  | { kind: "article" | "podcast"; locale: string; id: string; version: string; text: string };

type Grant = { user: string; session: number; generation: number };
let grant: Grant | null = null;
let playing: { kind: AnnaRequest["kind"]; controller: AbortController } | null = null;
const listeners = new Set<() => void>();
const changed = () => listeners.forEach(fn => fn());
export function subscribeVoice(fn: () => void) {
  listeners.add(fn);
  return () => { listeners.delete(fn); };
}
export function stopWebVoice() {
  const old = playing;
  playing = null;
  old?.controller.abort();
  if (old) changed();
}
export function revokeVoice() {
  grant = null;
  stopWebVoice();
  changed();
}
export function hasVoicePermission(state = aiConsent.getState()) {
  return !!grant && state.status === "allowed" && state.userId === grant.user
    && state.session === grant.session && grant.generation === getSessionGeneration();
}
export function allowVoice(expected: AIConsentState) {
  const state = aiConsent.getState();
  if (!webAnnaAvailable || state.status !== "allowed" || !state.userId
      || expected.userId !== state.userId || expected.session !== state.session
      || expected.status !== "allowed" || state.version !== AI_CONSENT_VERSION) return;
  grant = { user: state.userId, session: state.session, generation: getSessionGeneration() };
  changed();
}
if (webAnnaAvailable) {
  subscribeSessionBoundary(revokeVoice);
  aiConsent.subscribe(state => {
    if (grant && (state.userId !== grant.user || state.session !== grant.session ||
        !["loading", "allowed"].includes(state.status))) revokeVoice();
  });
  window.addEventListener("pagehide", revokeVoice);
}

function validWav(buf: ArrayBuffer) {
  // Only accept Nuri's canonical WAV envelope, not arbitrary browser-decodable media.
  if (buf.byteLength <= 44 || buf.byteLength > 2640044 || buf.byteLength % 2) return false;
  const view = new DataView(buf);
  return view.getUint32(0) === 0x52494646 && view.getUint32(8) === 0x57415645
    && view.getUint32(4, true) === buf.byteLength - 8 && view.getUint16(20, true) === 1
    && view.getUint16(22, true) === 1 && view.getUint32(24, true) === 24000
    && view.getUint16(34, true) === 16 && view.getUint32(36) === 0x64617461
    && view.getUint32(40, true) === buf.byteLength - 44 && new Uint8Array(buf, 44).some(Boolean);
}

// One player for the entire tab. Unlock audio in the click handler, but create
// no provider request until both permissions and the live config are verified.
export async function playWebVoice(input: AnnaRequest, current: () => boolean) {
  if (!webAnnaAvailable || !hasVoicePermission() || !current()) throw Error("permission");
  if (input.kind !== "reply" && !["zh-CN", "zh-TW", "en"].includes(input.locale)) throw Error("locale");
  const expected = grant;
  stopWebVoice();
  const controller = new AbortController();
  const { signal } = controller;
  const audio = new AudioContext();
  const check = () => {
    if (signal.aborted || !current() || grant !== expected || !hasVoicePermission()) throw Error("cancelled");
  };
  playing = { controller, kind: input.kind };
  changed();
  const close = () => { if (audio.state !== "closed") void audio.close().catch(() => {}); };
  signal.addEventListener("abort", close, { once: true });
  const request = async (path: string, body?: object) => {
    const lease = await aiConsent.authorize(await auth.getToken());
    check();
    aiConsent.assertCurrent(lease);
    if (lease.userId !== expected?.user) throw Error("owner");
    const response = await fetch("/api" + path, {
      method: body ? "POST" : "GET", cache: "no-store", redirect: "error", signal,
      headers: { Authorization: "Bearer " + lease.token,
        ...(body ? { "Content-Type": "application/json", "X-Nuri-Voice-Consent": consent } : {}) },
      body: body && JSON.stringify(body),
    });
    check();
    aiConsent.assertCurrent(lease);
    if (!response.ok || (body && response.headers.get("X-Nuri-Voice") !== voice)) throw Error("voice");
    return response;
  };
  let timer: ReturnType<typeof setTimeout> | undefined;
  let timedOut = false;
  const deadline = () => { timedOut = true; controller.abort(); };
  try {
    timer = setTimeout(deadline, 30000);
    await audio.resume();
    check();
    const cfg = await (await request("/voice/config")).json();
    if (cfg.voice !== voice || cfg.provider !== "elevenlabs" || cfg.consent_version !== consent) throw Error("config");
    let total = 0;
    for (let part = 0; ; part++) {
      clearTimeout(timer);
      timer = setTimeout(deadline, 30000);
      check();
      let more = false;
      let bytes: ArrayBuffer;
      if (input.kind === "reply") {
        if (![input.session, input.message].every(id => /^[a-zA-Z0-9_-]+$/.test(id)) || part > 120) throw Error("reply");
        const path = "/chat/sessions/" + input.session + "/messages/" + input.message + "/audio?voice=" + voice + "&part=" + part;
        const reply = await (await request(path, {})).json();
        if (reply.voice !== voice || typeof reply.has_more !== "boolean" ||
            typeof reply.audio_base64 !== "string" || reply.audio_base64.length > 3600000) throw Error("reply");
        more = reply.has_more;
        bytes = Uint8Array.from(atob(reply.audio_base64 as string), c => c.charCodeAt(0)).buffer;
      } else {
        const base = { locale: input.locale, voice, ai_consent_version: AI_CONSENT_VERSION };
        const response = input.kind === "preview" ? await request("/voice/preview", base)
          : await request("/push/narration", { ...base, daily_post_id: input.id, content_version: input.version,
              text: input.text, narration_mode: input.kind, part });
        if (input.kind !== "preview") {
          const count = Number(response.headers.get("X-Nuri-Narration-Part-Count"));
          if (!Number.isInteger(count) || count <= part || count > 24000 || (total && total !== count)) throw Error("count");
          total = count;
          more = part + 1 < count;
          if (response.headers.get("X-Nuri-Narration-Has-More") !== String(more)) throw Error("parts");
        }
        if (!response.headers.get("Content-Type")?.startsWith("audio/wav")) throw Error("type");
        bytes = await response.arrayBuffer();
      }
      check();
      if (!validWav(bytes)) throw Error("audio");
      const decoded = await audio.decodeAudioData(bytes);
      check();
      clearTimeout(timer);
      await new Promise<void>((resolve, reject) => {
        const src = audio.createBufferSource();
        src.buffer = decoded;
        src.connect(audio.destination);
        const aborted = () => reject(Error("cancelled"));
        signal.addEventListener("abort", aborted, { once: true });
        src.onended = () => {
          signal.removeEventListener("abort", aborted);
          resolve();
        };
        src.start();
      });
      check();
      if (!more) return true;
    }
  } catch (error) {
    if (signal.aborted && !timedOut) return false;
    throw error;
  } finally {
    clearTimeout(timer);
    if (playing?.controller === controller) {
      playing = null;
      changed();
    }
    signal.removeEventListener("abort", close);
    close();
  }
}
