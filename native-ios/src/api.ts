// Client for backend/main.py's /api/* routes. Grouped the same way as the
// route sections there (Children, Feed, Collections, ...) so the two stay
// easy to cross-reference.

import { API } from "./theme";
import { isPreviewMode, previewRequest } from "./preview-api";
import { storage } from "./utils/storage";
import { AIConsentController, requiresAIConsent } from "./aiConsent";
import { assertSessionGeneration, getIdentityGeneration, getSessionGeneration, invalidateSession, subscribeSessionBoundary, SessionChangedError } from "./sessionBoundary";
import type { ActivityLocale, ActivityPreferences, ActivityPreferencesPatch, LocalActivities, LocalActivity } from "./localActivities";

export type PersonalizedResourceStatus =
  | "research_on_open"
  | "reviewed"
  | "reviewed_fallback"
  | "consent_required"
  | "unavailable"
  | "urgent_suppressed"
  | string;

export type PersonalizedContentCategory = "authority" | "featured" | "case";

export type ResourceLocale = "en" | "zh-CN" | "zh-TW";

export type ResourceTranslationType =
  | "nuri_guide"
  | "official_translation"
  | "original";

export type ResourceReadiness =
  | "ready"
  | "preparing"
  | "retryable"
  | "unavailable";

export type PreparedLearningResource = {
  id: string;
  kind: "article" | "video";
  title: string;
  publisher: string;
  author?: string;
  updated_at?: string;
  language?: string;
  source_language?: ResourceLocale;
  display_locale?: ResourceLocale;
  chinese_guide?: string;
  translation_type?: ResourceTranslationType;
  translation_disclaimer?: string;
  spoken_language?: "mandarin" | "english" | "not_applicable" | string;
  estimated_minutes?: number;
  reading_minutes?: number;
  duration_minutes?: number;
  description?: string;
  url?: string;
  content_category?: PersonalizedContentCategory;
  [key: string]: unknown;
};

export type PreparedResourcePair = {
  pair_id: string;
  resources: PreparedLearningResource[];
};

export type PersonalizedFeedItem = {
  id: string;
  title: string;
  summary?: string;
  publisher?: string;
  topic?: string;
  topic_label?: string;
  content_category?: PersonalizedContentCategory;
  content_category_label?: string;
  content_category_eyebrow?: string;
  content_category_description?: string;
  delivery_title?: string;
  source_label?: string;
  language_label?: string;
  estimated_time_label?: string;
  applicable_stage?: string;
  child_age_context?: string;
  guide?: string;
  action_steps?: string[];
  personalization_reason?: string;
  is_conversation_match?: boolean;
  related_session_id?: string | null;
  context_created_at?: string | null;
  recommendation_id?: string | null;
  rank?: number;
  category_preference_weight?: number;
  is_primary_exposure_category?: boolean;
  resource_status?: PersonalizedResourceStatus;
  resource_readiness?: ResourceReadiness;
  resource_pair_complete?: boolean;
  prepared_content_set_id?: string | null;
  active_pair_id?: string | null;
  alternate_count?: number;
  alternate_resource_pairs?: PreparedResourcePair[];
  resources?: PreparedLearningResource[];
  research_status?: string;
  curation_mode?: string;
  resource_summary?: {
    preferred_locale?: string;
    categories?: Record<string, Record<string, number>>;
  };
};

export type PersonalizedFeedResponse = {
  items: PersonalizedFeedItem[];
  pending_items?: PersonalizedFeedItem[];
  personalization_mode: string;
  recommendation_set_id?: string | null;
  publication_state?: "ready" | "preparing" | string;
  feed_request_id?: string | null;
  model_version?: string | null;
  matched_topic?: string | null;
  related_session_id?: string | null;
  generated_at?: string;
  category_mix?: Record<PersonalizedContentCategory, number>;
  initial_content_category?: PersonalizedContentCategory;
};

export type PreparedFeedItem = {
  recommendation_id: string;
  content_category: PersonalizedContentCategory;
  delivery_title?: string;
  source_label?: string;
  language_label?: string;
  estimated_time_label?: string;
  applicable_stage?: string;
  child_age_context?: string;
  guide?: string;
  action_steps?: string[];
  resource_readiness: ResourceReadiness;
  resource_pair_complete: boolean;
  prepared_content_set_id?: string | null;
  active_pair_id?: string | null;
  alternate_count?: number;
  alternate_resource_pairs?: PreparedResourcePair[];
  resources?: PreparedLearningResource[];
  research_status?: string;
};

export type PrepareFeedResponse = {
  items: PreparedFeedItem[];
  recommendation_set_id?: string | null;
  publication_state?: "ready" | "preparing" | string;
  upgrade_state?: "ready" | "preparing" | string;
};

export type RecommendationEventName =
  | "feed_impression"
  | "card_open"
  | "detail_view"
  | "favorite"
  | "external_resource_click"
  | "continue_chat"
  | "detail_dwell"
  | "helpful"
  | "not_relevant"
  | "content_refresh";

/** Why a parent reports an AI reply (POST .../messages/{id}/report). */
export type ChatReportReason = "harmful" | "offensive" | "misleading" | "other";

export type RecommendationFeedbackReason =
  | "topic_mismatch"
  | "already_seen"
  | "repetitive"
  | "wrong_language"
  | "source_not_useful"
  | "too_long"
  | "too_commercial"
  | "not_now";

/**
 * Privacy-safe interaction data used to improve recommendation ordering.
 * Never add conversation text, names, email addresses, or other user content.
 */
export type RecommendationEventInput = {
  event: RecommendationEventName;
  card_id?: string;
  recommendation_id?: string;
  feed_request_id?: string;
  resource_id?: string;
  resource_kind?: "article" | "video";
  content_category?: "authority" | "featured" | "case";
  locale?: string;
  position?: number;
  duration_ms?: number;
  value?: number;
  reason?: RecommendationFeedbackReason;
};

// Sent by a native shell — iOS through `nuri:apns-token`, Android through
// `nuri:fcm-token` — and forwarded here unchanged in meaning; field names follow
// the backend, where `apns_token` holds the FCM token for Android.
export type PushDeviceRegistration = {
  installation_id: string;
  platform: "ios" | "android";
  apns_token: string;
  apns_environment: "sandbox" | "production";
  bundle_id: string;
  app_version?: string;
  build_number?: string;
  locale?: string;
  time_zone?: string;
  permission_status: "not_determined" | "denied" | "authorized" | "provisional";
};

/** A tapped notification, now written into the conversation as NURI's message. */
/** Existing backend NotificationPreferencesPatch; omitted keys are preserved. */
export type NotificationPreferences = {
 enabled:boolean;reminders_enabled:boolean;chat_enabled:boolean;care_enabled:boolean;
 quiet_hours_start:string;quiet_hours_end:string;time_zone:string;max_per_day:number;show_preview:boolean;
};
export type NotificationHistoryItem = {
  id: string;
  kind: string;
  title: string;
  body: string;
  sent_at: string;
  local_activity_id?: string | null;
};
export type OpenedNotification = {
  session_id: string;
  kind: "care" | "daily_post" | "daily_video";
};

/** The server may write this once with a model after the conversation ends. */
export type MainCheckin = {
  state: "ready" | "active" | "none" | "unavailable";
  session_id?: string;
  id?: string;
  topic?: string;
  line?: string;
  opened?: boolean;
};

export type MainConversationPreview = {
  has_conversation: boolean;
  session_id: string | null;
  title?: string | null;
  last_activity_at?: string | null;
  last_user_message?: {
    id: string;
    text: string;
    created_at?: string | null;
  } | null;
  last_message?: {
    id: string;
    role: "ai" | "user";
    text: string;
    created_at?: string | null;
  } | null;
  memory_preview?: {
    category: string;
    key: string;
    text: string;
    updated_at?: string;
  } | null;
};

function createRecommendationEventId(): string {
  const randomUuid = globalThis.crypto?.randomUUID?.();
  if (randomUuid) return randomUuid;
  return `evt_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 14)}`;
}

// ── Daily post card (backend/feed/daily_post.py) ────────────────────────────
export type DailyPostSource = {
  n: number;
  title: string;
  url: string;
  platform: "xiaohongshu" | "facebook" | "instagram" | "threads" | "web";
  label: string;
};

export type DailyPostCard = {
  id: string;
  content_version?: string;
  read_aloud_text?: string;
  podcast_script?: string;
  playback_mode?: string;
  /** Pass to startSession({ card_id }) to talk it through with NURI. */
  card_id: string;
  day: string;
  platform: string;
  source_url: string;
  source_label: string;
  format?: "post" | "summary";
  source_count?: number;
  source_platforms?: DailyPostSource["platform"][];
  sources?: DailyPostSource[];
  takeaway_sources?: number[][];
  /** Forward-compatible optional source media; never substitute design art. */
  thumbnail_url?: string | null;
  image_url?: string | null;
  published_at: string | null;
  question?: string;
  situation?: string;
  post_topic?: string;
  headline: string;
  takeaways: string[];
  /** Verbatim from the post, or "" when no clean quote could be verified. */
  excerpt: string;
  excerpt_lang: "zh" | "en" | "";
  why_this: string;
  caution: string;
  author_kind: "parent" | "parent_group_answers";
  summary_source: "post" | "facebook_ai_summary" | "summary";
  concern: string;
  basis: "conversation" | "profile";
  locale: string;
  /** Who the greeting addresses: "其他妈妈" for a mom, "其他家长" otherwise. */
  audience: "mom" | "parent";
  nickname: string;
};

export type DailyPostResponse = {
  state: "ready" | "pending" | "empty" | "unavailable" | "disabled";
  day: string;
  tz?: string;
  card: DailyPostCard | null;
  retry_after_s?: number;
};

// Matches backend/feed/daily_video.py's public_card, not a YouTube catalog.
export type DailyVideoCard = {
  id: string;
  card_id: string;
  day: string;
  platform: "youtube";
  video_id: string;
  source_url: string;
  thumbnail_url: string;
  title: string;
  display_title: string;
  channel: string;
  speaker_kind: "pediatrician" | "psychologist" | "institution" | "educator" | "creator";
  video_lang: "zh" | "en";
  video_topic?: string;
  /** AI-written short preview based on the title and public search snippet,
   * not a transcript or analysis of the full video. */
  key_points?: string;
  /** Empty until the detail page explicitly asks for a generated summary. */
  summary: string;
  concern: string;
  basis: "conversation" | "profile";
  locale: string;
  nickname: string;
  intro: string;
};

export type DailyVideoResponse = {
  state: "ready" | "pending" | "empty" | "unavailable" | "disabled";
  day: string;
  tz?: string;
  card: DailyVideoCard | null;
  retry_after_s?: number;
};

/** The device's IANA zone, so "today" is the parent's today. */
export function deviceTimeZone(): string | undefined {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || undefined;
  } catch {
    return undefined;
  }
}

export type RegisterResult = {
  verification_required: true;
  email: string;
  /** Seconds until the server will send another code. */
  resend_after: number;
};

export type CodeSent = { ok: true; resend_after: number };

export type AuthResponse = {
  access_token: string;
  token_type: "bearer";
  user: {
    id: string;
    email: string;
    nickname?: string | null;
    city?: string | null;
    onboarding_completed?: boolean;
    top_concerns?: string[] | null;
    [key: string]: unknown;
  };
};

export type GoogleLoginResult = AuthResponse & { created: boolean };

export type AppleChallengePurpose = "signin" | "link" | "delete";
export type AppleCredential = {
  identity_token: string;
  authorization_code: string;
  nonce: string;
  first_name?: string;
  last_name?: string;
};
export type AppleLoginResult = AuthResponse & { created: boolean };
export type DeleteAccountResult = { ok: boolean; account_deleted: boolean; subscription_cancelled: boolean; apple_revocation_pending?: boolean };

// ── Token storage ────────────────────────────────────────────────────────────
const TOKEN_KEY = "auth_token";
// Last known onboarding state. Lets the launch route send a returning user to
// the right screen even when /auth/me is briefly unreachable, instead of
// treating an unanswered server as a signed-out user.
const ONBOARDED_KEY = "onboarding_completed";
const sessionListeners = new Set<(token: string | null) => void>();
let signingOut = false;
let locallySignedOut = false;
let replacingSession = false;
let authChange: Promise<unknown> = Promise.resolve();
let pushWrite: Promise<unknown> = Promise.resolve();
let pushCleanupRetry: Promise<{ pending: boolean; retryUntil: number | null }> | null = null;
const MAX_PUSH_CLEANUP_AGE_MS = 5 * 60 * 1000;
const pendingPushCleanups = new Map<number, { installationId: string; token: string; expiresAt: number }>();
const unconfirmedPushInstallations = new Set<string>();
let cleanupSequence = 0;

export class AuthSignOutError extends Error {
  constructor(public readonly code: "PUSH_CLEANUP_PENDING" | "LOCAL_SIGNOUT_FAILED") {
    super(code === "PUSH_CLEANUP_PENDING"
      ? "尚未确认停止此设备的账号推送，请联网重试，或仅退出本机并在系统设置中关闭通知。"
      : "本机登录凭据未能删除，请重试；应用重启后可能恢复原登录状态。");
    this.name = "AuthSignOutError";
  }
}

function queuePushWrite<T>(change: () => Promise<T>): Promise<T> {
  const next = pushWrite.then(change, change);
  pushWrite = next.catch(() => {});
  return next;
}

function rememberPushCleanup(installationId: string, token: string, expiresAt = Date.now() + MAX_PUSH_CLEANUP_AGE_MS) {
  unconfirmedPushInstallations.add(installationId);
  if (expiresAt <= Date.now()) return;
  if ([...pendingPushCleanups.values()].some((entry) => entry.installationId === installationId && entry.token === token)) return;
  const key = ++cleanupSequence;
  pendingPushCleanups.set(key, { installationId, token, expiresAt });
  // The expiry closure captures only an integer, never the old JWT.
  const expiry = setTimeout(() => pendingPushCleanups.delete(key), expiresAt - Date.now());
  (expiry as unknown as { unref?: () => void }).unref?.();
}

function forgetPushCleanup(installationId: string, token?: string) {
  pendingPushCleanups.forEach((entry, key) => {
    if (entry.installationId === installationId && (token === undefined || entry.token === token)) pendingPushCleanups.delete(key);
  });
  if (![...pendingPushCleanups.values()].some((entry) => entry.installationId === installationId)) {
    unconfirmedPushInstallations.delete(installationId);
  }
}

function getPushCleanupStatus() {
  pendingPushCleanups.forEach((entry, key) => {
    if (entry.expiresAt <= Date.now()) pendingPushCleanups.delete(key);
  });
  const expiries = [...pendingPushCleanups.values()].map((entry) => entry.expiresAt);
  return { pending: unconfirmedPushInstallations.size > 0, retryUntil: expiries.length ? Math.max(...expiries) : null };
}

async function performPushDeactivation(installationId: string, token: string, retryExpiresAt?: number): Promise<void> {
  try {
    await req(`/mobile/push-devices/${encodeURIComponent(installationId)}`, { method: "DELETE" }, 2500, token);
    forgetPushCleanup(installationId, token);
    if (locallySignedOut && await storage.getItem<string | null>(PUSH_INSTALLATION_KEY, null) === installationId) {
      await storage.removeItem(PUSH_INSTALLATION_KEY);
    }
  } catch (error) {
    // A retry that fails after expiry must not open a fresh retention window.
    rememberPushCleanup(installationId, token, retryExpiresAt);
    throw error;
  }
}

function deactivatePushInstallation(installationId: string, token: string): Promise<void> {
  return queuePushWrite(() => performPushDeactivation(installationId, token));
}

function retryPendingPushCleanup() {
  if (pushCleanupRetry) return pushCleanupRetry;
  getPushCleanupStatus();
  // Queued retry closures hold only numeric keys, not JWTs. Re-check expiry at
  // execution, and coalesce route/foreground events while a retry is running.
  pushCleanupRetry = Promise.allSettled([...pendingPushCleanups.keys()].map((key) =>
    queuePushWrite(async () => {
      const entry = pendingPushCleanups.get(key);
      if (!entry || entry.expiresAt <= Date.now()) {
        pendingPushCleanups.delete(key);
        return;
      }
      await performPushDeactivation(entry.installationId, entry.token, entry.expiresAt);
    }),
  )).then(getPushCleanupStatus).finally(() => { pushCleanupRetry = null; });
  return pushCleanupRetry;
}

function publishSession(token: string | null) {
  invalidateSession();
  aiConsent.sessionChanged();
  sessionListeners.forEach((listener) => {
    try { listener(token); } catch { /* Session storage still owns login/logout. */ }
  });
}

function queueAuthChange<T>(change: () => Promise<T>): Promise<T> {
  const next = authChange.then(change, change);
  authChange = next.catch(() => {});
  return next;
}

async function getToken(): Promise<string | null> {
  if (signingOut || locallySignedOut || replacingSession) return null;
  const token = (await storage.secureGet(TOKEN_KEY, "")) || null;
  return signingOut || locallySignedOut || replacingSession ? null : token;
}

// The native install id the current session registered for push, written by
// src/usePushBridge.ts. Only a page running inside the native shell ever has
// one, so for every browser visitor the sign-out path below costs nothing.
export const PUSH_INSTALLATION_KEY = "nuri.push.installation_id";

export const auth = {
  TOKEN_KEY,
  setToken: (t: string, options?: { expectedGeneration?: number }) => queueAuthChange(async () => {
    // A late login must not overwrite a newer login already ahead in this queue.
    if (options?.expectedGeneration !== undefined && options.expectedGeneration !== getSessionGeneration()) return false;
    replacingSession = true;
    invalidateSession(true);
    aiConsent.sessionChanged(); // Invalidate old AI work before the Keychain write begins.
    let saved = false;
    try { saved = await storage.secureSet(TOKEN_KEY, t); }
    finally { replacingSession = false; invalidateSession(); }
    if (saved) {
      locallySignedOut = false;
      publishSession(t);
    }
    return saved;
  }),
  clearToken: (options?: { forceLocal?: boolean; expectedToken?: string | null; expectedGeneration?: number }): Promise<boolean> => queueAuthChange(async () => {
    const token = (await storage.secureGet(TOKEN_KEY, "")) || null;
    if (options?.expectedGeneration !== undefined && options.expectedGeneration !== getSessionGeneration()) return false;
    // Compare inside the same queue as setToken: a late 401 must not retire a
    // newer account, even when that login was already queued before recovery.
    // The captured token is memory-only and is never logged or put in errors.
    if (options && "expectedToken" in options && token !== options.expectedToken) return false;
    signingOut = true;
    publishSession(null);
    const installationId = await storage.getItem<string | null>(PUSH_INSTALLATION_KEY, null);
    try {
      if (installationId && token) {
        if (options?.forceLocal) {
          rememberPushCleanup(installationId, token);
        } else {
          try {
            await deactivatePushInstallation(installationId, token);
            await storage.removeItem(PUSH_INSTALLATION_KEY);
          } catch {
            // Ordinary logout is incomplete; the UI offers retry or an
            // explicitly labelled local-only exit with notification caveats.
            publishSession(token);
            throw new AuthSignOutError("PUSH_CLEANUP_PENDING");
          }
        }
      }
      locallySignedOut = true;
      const removed = await storage.secureRemove(TOKEN_KEY);
      if (!removed) throw new AuthSignOutError("LOCAL_SIGNOUT_FAILED");
      await storage.removeItem(ONBOARDED_KEY);
      return true;
    } finally {
      signingOut = false;
      invalidateSession();
    }
  }),
  getPushCleanupStatus,
  retryPendingPushCleanup,
  subscribeSessionChange: (listener: (token: string | null) => void) => {
    sessionListeners.add(listener);
    return () => { sessionListeners.delete(listener); };
  },
  getToken,
  getSessionGeneration,
  getIdentityGeneration,
  subscribeSessionBoundary,
  setOnboarded: (done: boolean, options?: { expectedToken?: string | null; expectedGeneration?: number }): Promise<boolean> => queueAuthChange(async () => {
    if (options?.expectedGeneration !== undefined && options.expectedGeneration !== getSessionGeneration()) return false;
    if (options && "expectedToken" in options) {
      const token = (await storage.secureGet(TOKEN_KEY, "")) || null;
      if (signingOut || locallySignedOut || token !== options.expectedToken) return false;
    }
    if (options?.expectedGeneration !== undefined && options.expectedGeneration !== getSessionGeneration()) return false;
    return storage.setItem(ONBOARDED_KEY, done);
  }),
  getOnboarded: () => storage.getItem(ONBOARDED_KEY, false),
};

// Budget for a full chat turn. Must exceed the backend's own OpenAI timeout,
// otherwise the client gives up while the server is still working — which just
// makes users resend and stack duplicate work.
const CHAT_TIMEOUT_MS = 90000;

// Carries the HTTP status so callers can tell "the server rejected this" from
// "the request never landed". Without it, a timeout is indistinguishable from a
// 401 — and treating the two alike is how a cold start became a forced logout.
export class ApiError extends Error {
  readonly status: number;
  /** The server's `detail` when it is a string — the auth routes put a stable
   *  code there (CODE_WRONG, EMAIL_NOT_VERIFIED, …) for the screen to word. */
  readonly detail: string;
  /** From the error envelope; set on 429s. */
  readonly retryAfterMs: number | null;
  constructor(status: number, path: string, detail: string) {
    super(`API ${path} ${status}: ${detail}`);
    this.status = status;
    let parsed: any = null;
    try { parsed = JSON.parse(detail); } catch { /* not JSON */ }
    this.detail = typeof parsed?.detail === "string" ? parsed.detail
      : typeof parsed?.detail?.code === "string" ? parsed.detail.code : "";
    this.retryAfterMs =
      typeof parsed?.error?.retry_after_ms === "number" ? parsed.error.retry_after_ms : null;
  }
}

/** True only when the server actively rejected the credentials. */
export function isAuthError(err: unknown): boolean {
  return !!(err && typeof err === "object" && (err as any).status === 401);
}

/** The `detail` code of a failed API call, or "" for anything else. */
export function apiErrorDetail(err: unknown): string {
  return err && typeof err === "object" ? String((err as any).detail || "") : "";
}

// ── Fetch wrapper: attaches bearer token, applies a timeout ─────────────────
function logRequestFailure(path: string, init: RequestInit | undefined, started: number, error: unknown) {
  // Deliberately no URL/query, identifiers, body, headers, token or Error.message.
  const route = path.split("?")[0];
  const operation = route === "/auth/me" ? "identity" : route === "/chat/main/preview" ? "chat-preview"
    : route === "/chat/sessions" ? "chat-entry" : route === "/feed/daily-post" ? "daily-post"
    : route === "/feed/daily-video" ? "daily-video" : /^\/feed\/daily-video\/[^/]+\/summary$/.test(route) ? "video-summary"
    : route === "/chat/main/checkin" ? "chat-checkin"
    : route === "/feed/search" ? "knowledge-search" : /^\/feed\/[^/]+\/detail$/.test(route) ? "knowledge-detail" : "other";
  const failure = error && typeof error === "object" ? error as { status?: number; code?: string; name?: string; aiConsentRequired?: boolean } : {};
  const outcome = failure.status === 401 || failure.code === "AI_SESSION_CHANGED" || failure.name === "SessionChangedError" ? "session"
    : failure.aiConsentRequired ? "permission" : failure.name === "AbortError" ? "timeout" : typeof failure.status === "number" ? "service" : "connection";
  console.warn("[NURI request]", JSON.stringify({ operation, method: (init?.method || "GET").toUpperCase(), outcome,
    status: typeof failure.status === "number" ? failure.status : null, elapsedMs: Math.max(0, Date.now() - started) }));
}

async function req<T = any>(path: string, init?: RequestInit, timeoutMs = 12000, sessionToken?: string): Promise<T> {
  const started = Date.now();
  const generation = getSessionGeneration();
  // These operations deliberately finish for a captured owner after a switch.
  // Their callers implement owner-CAS cleanup and must receive true outcomes.
  const isolated = !path.startsWith("/mobile/push-devices") && path !== "/auth/account" && !["/billing/checkout", "/billing/portal"].includes(path);
  const assertCurrent = () => { if (isolated) assertSessionGeneration(generation); };
  const token = sessionToken === undefined ? await getToken() : sessionToken;
  assertCurrent();
  let lease = null;
  try { lease = requiresAIConsent(path, init) ? await aiConsent.authorize(token || null) : null; }
  catch (error) { logRequestFailure(path, init, started, error); throw error; }
  if (isPreviewMode) {
    if (lease) aiConsent.assertCurrent(lease);
    const value = await previewRequest(path, init) as T;
    assertCurrent();
    return value;
  }
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    ...((init?.headers as Record<string, string>) || {}),
  };
  if (token) headers.Authorization = `Bearer ${token}`;
  const method = (init?.method || "GET").toUpperCase();
  const requestInit: RequestInit = {
    ...init,
    headers,
    // Personalized data must be re-read when a screen regains focus. Making
    // every GET explicit here also protects native-web builds and intermediary
    // browser caches that do not consistently honor response-only directives.
    ...(method === "GET" ? { cache: "no-store" as RequestCache } : {}),
  };

  const check = async (res: Response) => {
    assertCurrent();
    if (!res.ok) { const detail = await res.text(); assertCurrent(); throw new ApiError(res.status, path, detail); }
    // A 204 has no body; parsing one threw, which made a successful DELETE
    // look like a failure to every caller.
    if (res.status === 204) return undefined;
    const result = await res.json();
    assertCurrent();
    return result;
  };

  // timeoutMs=0 means no timeout (used for long-running generation calls)
  if (!timeoutMs) {
    if (lease) aiConsent.assertCurrent(lease);
    assertCurrent();
    try { return await check(await fetch(API + path, requestInit)); }
    catch (error) { logRequestFailure(path, init, started, error); assertCurrent(); throw error; }
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  const unsubscribe = isolated ? subscribeSessionBoundary(() => controller.abort()) : () => {};
  try {
    if (lease) aiConsent.assertCurrent(lease);
    assertCurrent();
    return await check(
      await fetch(API + path, { ...requestInit, signal: controller.signal }),
    );
  } catch (error) {
    logRequestFailure(path, init, started, error);
    assertCurrent();
    throw error;
  } finally {
    unsubscribe();
    clearTimeout(timer);
  }
}

/** The authenticated JSON transport for feature modules (src/communityApi.ts):
 * same token, session-boundary and AI-consent handling as every call above. */
export function apiRequest<T = any>(path: string, init?: RequestInit, timeoutMs = 12000): Promise<T> {
  return req<T>(path, init, timeoutMs);
}

export const aiConsent = new AIConsentController({
  storage,
  getToken,
  resolveUser: async (token) => {
    const me = await req("/auth/me", undefined, 30000, token);
    return me?.id;
  },
});

// ── SSE chat streaming ───────────────────────────────────────────────────────
// Thrown when the host genuinely lacks the stream route (or returns a wrong
// content type). The caller can safely retry the shared payload against the
// non-streaming endpoint because every turn carries a stable client_message_id
// and the backend replays the already-persisted turn. Auth, rate-limit and 5xx
// responses are real failures and must not be resent. A failure *mid*-stream
// throws a plain Error instead, so the caller reloads rather than retrying while
// a response may still be in flight.
// Carries an explicit flag rather than relying on `instanceof`: subclassing
// Error survives transpilation poorly under Hermes/Babel, and a missed check
// here would silently disable the fallback.
export class StreamUnsupportedError extends Error {
  readonly streamUnsupported = true;
}

export function isStreamUnsupported(err: unknown): boolean {
  return !!(err && typeof err === "object" && (err as any).streamUnsupported);
}

// React Native's fetch resolves without a `body` stream; only web/RNW has one.
const SUPPORTS_FETCH_STREAM = (() => {
  try {
    const body = new Response("").body;
    return typeof TextDecoder !== "undefined" && typeof body?.getReader === "function";
  } catch {
    return false;
  }
})();

type SseEvent =
  | { type: "delta"; text: string }
  | { type: "done"; user_message: any; ai_messages: any[] }
  | { type: "error"; message?: string; code?: string; retryable?: boolean };

const STREAM_ROUTE_FALLBACK_STATUSES = new Set([404, 405, 415, 501]);

function streamHttpError(status: number, path: string, detail = "") {
  if (STREAM_ROUTE_FALLBACK_STATUSES.has(status)) {
    return new StreamUnsupportedError(`stream HTTP ${status}`);
  }
  return new ApiError(status, path, detail || "stream request failed");
}

/** Feed raw response text in; get whole `data:` events out. */
function makeSseParser(onEvent: (e: SseEvent) => void) {
  let buffered = "";
  return (chunk: string) => {
    buffered += chunk;
    const frames = buffered.split("\n\n");
    buffered = frames.pop() ?? "";
    for (const frame of frames) {
      for (const line of frame.split("\n")) {
        if (!line.startsWith("data: ")) continue;
        try {
          onEvent(JSON.parse(line.slice(6)));
        } catch {
          // A truncated frame is not worth failing the whole turn over.
        }
      }
    }
  };
}

/** Native transport: XHR exposes the response incrementally via onprogress. */
function xhrStream(
  url: string,
  headers: Record<string, string>,
  payload: string,
  feed: (chunk: string) => void,
): Promise<void> {
  let unsubscribe = () => {};
  return new Promise<void>((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    unsubscribe = subscribeSessionBoundary(() => {
      try { xhr.abort(); } finally { reject(new SessionChangedError()); }
    });
    xhr.open("POST", url);
    Object.entries(headers).forEach(([k, v]) => xhr.setRequestHeader(k, v));
    let consumed = 0;
    let started = false;
    const drain = () => {
      const text: string = xhr.responseText ?? "";
      if (text.length > consumed) {
        feed(text.slice(consumed));
        consumed = text.length;
      }
    };
    xhr.onreadystatechange = () => {
      if (
        xhr.readyState >= xhr.HEADERS_RECEIVED &&
        xhr.status >= 200 &&
        xhr.status < 300
      ) {
        started = true;
      }
    };
    xhr.onprogress = drain;
    xhr.onload = () => {
      // React Native does not consistently emit HEADERS_RECEIVED. Treat onload
      // as the authoritative HTTP result before consuming the final bytes.
      if (xhr.status < 200 || xhr.status >= 300) {
        reject(streamHttpError(xhr.status, url, xhr.responseText || ""));
        return;
      }
      const contentType = xhr.getResponseHeader("content-type") || "";
      if (!contentType.includes("text/event-stream")) {
        reject(new StreamUnsupportedError("stream not supported by host"));
        return;
      }
      drain();
      resolve();
    };
    xhr.onerror = () =>
      reject(started ? new Error("stream failed") : new StreamUnsupportedError("stream failed"));
    xhr.ontimeout = () => reject(new Error("stream timed out"));
    xhr.timeout = CHAT_TIMEOUT_MS;
    xhr.send(payload);
  }).finally(() => unsubscribe());
}

/**
 * Stream one chat turn, invoking `onDelta` as text arrives. Resolves with the
 * same shape as the non-streaming endpoint.
 */
async function streamMessage(
  sid: string,
  body: any,
  onDelta: (chunk: string) => void,
): Promise<{ user_message: any; ai_messages: any[] }> {
  if (isPreviewMode) throw new StreamUnsupportedError("preview mode");

  const generation = getSessionGeneration();
  const token = await getToken();
  assertSessionGeneration(generation);
  const lease = await aiConsent.authorize(token);
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    Accept: "text/event-stream",
  };
  if (token) headers.Authorization = `Bearer ${token}`;

  const url = `${API}/chat/sessions/${sid}/messages/stream`;
  const payload = JSON.stringify(body);

  let result: { user_message: any; ai_messages: any[] } | null = null;
  let failure: string | null = null;
  const feed = makeSseParser((e) => {
    if (generation !== getSessionGeneration()) return;
    if (e.type === "delta") onDelta(e.text);
    else if (e.type === "done") result = { user_message: e.user_message, ai_messages: e.ai_messages };
    else if (e.type === "error") failure = e.message || "stream error";
  });

  if (!SUPPORTS_FETCH_STREAM) {
    aiConsent.assertCurrent(lease);
    assertSessionGeneration(generation);
    try { await xhrStream(url, headers, payload, feed); }
    catch (error) { assertSessionGeneration(generation); throw error; }
  } else {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), CHAT_TIMEOUT_MS);
    const unsubscribe = subscribeSessionBoundary(() => controller.abort());
    try {
      aiConsent.assertCurrent(lease);
      assertSessionGeneration(generation);
      const res = await fetch(url, {
        method: "POST",
        headers,
        body: payload,
        signal: controller.signal,
      });
      if (!res.ok) {
        const detail = await res.text();
        assertSessionGeneration(generation);
        throw streamHttpError(res.status, url, detail);
      }
      // A host that buffers the response (or an old backend) won't send SSE.
      if (
        typeof res.body?.getReader !== "function" ||
        !(res.headers.get("content-type") || "").includes("text/event-stream")
      ) {
        throw new StreamUnsupportedError("stream not supported by host");
      }
      const reader = res.body.getReader();
      const decoder = new TextDecoder();
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        feed(decoder.decode(value, { stream: true }));
      }
      feed(decoder.decode());
    } catch (error) {
      assertSessionGeneration(generation);
      throw error;
    } finally {
      unsubscribe();
      clearTimeout(timer);
    }
  }

  assertSessionGeneration(generation);
  if (failure) throw new Error(failure);
  if (!result) throw new Error("stream ended without a result");
  return result;
}

export const api = {
  // ── Children ──────────────────────────────────────────────────────────────
  listChildren: () => req("/children"),
  addChild: (b: any) => req("/children", { method: "POST", body: JSON.stringify(b) }),
  updateChild: (id: string, b: any) =>
    req(`/children/${id}`, { method: "PUT", body: JSON.stringify(b) }),
  deleteChild: (id: string) => req(`/children/${id}`, { method: "DELETE" }),

  // ── Feed ──────────────────────────────────────────────────────────────────
  getFeed: (shuffle = false) => req(`/feed${shuffle ? "?shuffle=true" : ""}`),
  getPersonalizedFeed: (count = 3, clientRefresh?: string) =>
    req<PersonalizedFeedResponse>(
      `/feed/personalized?count=${count}&presentation=category_cards${
        clientRefresh
          ? `&client_refresh=${encodeURIComponent(clientRefresh.slice(0, 128))}`
          : ""
      }`,
    ),
  preparePersonalizedFeed: (
    items: { card_id: string; recommendation_id: string }[],
  ) =>
    req<PrepareFeedResponse>(
      "/feed/research/prepare",
      { method: "POST", body: JSON.stringify({ items }) },
      110000,
    ),
  getCardDetail: (
    id: string,
    sessionId?: string,
    contextCreatedAt?: string,
    recommendationId?: string,
    contentCategory?: PersonalizedContentCategory,
    preparedContentSetId?: string,
  ) => {
    const query = [
      sessionId ? `session_id=${encodeURIComponent(sessionId)}` : "",
      contextCreatedAt
        ? `context_created_at=${encodeURIComponent(contextCreatedAt)}`
        : "",
      recommendationId
        ? `recommendation_id=${encodeURIComponent(recommendationId)}`
        : "",
      contentCategory
        ? `content_category=${encodeURIComponent(contentCategory)}`
        : "",
      preparedContentSetId
        ? `prepared_content_set_id=${encodeURIComponent(preparedContentSetId)}`
        : "",
    ].filter(Boolean).join("&");
    return req(`/feed/${id}/detail${query ? `?${query}` : ""}`);
  },
  // The detail first paints its reviewed fallback, then this longer request
  // replaces it with a citation-backed article/video pair for this category.
  getCardResearch: (
    id: string,
    sessionId?: string,
    contextCreatedAt?: string,
    recommendationId?: string,
    contentCategory?: PersonalizedContentCategory,
  ) => {
    const query = [
      sessionId ? `session_id=${encodeURIComponent(sessionId)}` : "",
      contextCreatedAt
        ? `context_created_at=${encodeURIComponent(contextCreatedAt)}`
        : "",
      recommendationId
        ? `recommendation_id=${encodeURIComponent(recommendationId)}`
        : "",
      contentCategory
        ? `content_category=${encodeURIComponent(contentCategory)}`
        : "",
    ].filter(Boolean).join("&");
    return req(
      `/feed/${id}/research${query ? `?${query}` : ""}`,
      { method: "POST" },
      110000
    );
  },
  getNextResourcePair: (
    id: string,
    sessionId?: string,
    contextCreatedAt?: string,
    recommendationId?: string,
    contentCategory?: PersonalizedContentCategory,
    excludeResourceIds: string[] = [],
    targetPairId?: string,
  ) => {
    const query = [
      "refresh=true",
      sessionId ? `session_id=${encodeURIComponent(sessionId)}` : "",
      contextCreatedAt
        ? `context_created_at=${encodeURIComponent(contextCreatedAt)}`
        : "",
      recommendationId
        ? `recommendation_id=${encodeURIComponent(recommendationId)}`
        : "",
      contentCategory
        ? `content_category=${encodeURIComponent(contentCategory)}`
        : "",
      excludeResourceIds.length
        ? `exclude_resource_ids=${encodeURIComponent(excludeResourceIds.slice(0, 20).join(","))}`
        : "",
      targetPairId
        ? `target_pair_id=${encodeURIComponent(targetPairId.slice(0, 160))}`
        : "",
    ].filter(Boolean).join("&");
    return req(
      `/feed/${id}/research?${query}`,
      { method: "POST" },
      110000,
    );
  },
  getAltCard: (exclude: string) =>
    req(`/feed/alt?exclude=${encodeURIComponent(exclude)}`),
  searchCards: (q: string, type?: string) =>
    req(`/feed/search?q=${encodeURIComponent(q)}${type ? `&type=${encodeURIComponent(type)}` : ""}`),
  generateCards: (b: { session_id?: string; keywords?: string[]; count?: number }) =>
    req(`/feed/generate`, { method: "POST", body: JSON.stringify(b) }, 0),

  // ── Collections ───────────────────────────────────────────────────────────
  listCollections: () => req(`/collections`),
  createCollection: (name: string) =>
    req(`/collections`, { method: "POST", body: JSON.stringify({ name }) }),
  renameCollection: (id: string, name: string) =>
    req(`/collections/${id}`, { method: "PUT", body: JSON.stringify({ name }) }),
  deleteCollection: (id: string) =>
    req(`/collections/${id}`, { method: "DELETE" }),

  // ── Favorites ─────────────────────────────────────────────────────────────
  listFavorites: () => req(`/favorites`),
  toggleFavorite: (card_id: string) =>
    req(`/favorites/toggle`, { method: "POST", body: JSON.stringify({ card_id }) }),
  saveFavorite: (card_id: string, collection_id: string) =>
    req(`/favorites/save`, { method: "POST", body: JSON.stringify({ card_id, collection_id }) }),

  // ── Analytics ─────────────────────────────────────────────────────────────
  trackEvent: (event: string, payload: any = {}) =>
    req(`/analytics`, { method: "POST", body: JSON.stringify({ event, ...payload }) }),

  trackRecommendationEvent: (payload: RecommendationEventInput) =>
    req(`/recommendations/events`, {
      method: "POST",
      body: JSON.stringify({
        client_event_id: createRecommendationEventId(),
        ...payload,
      }),
    }),

  // ── Chat ──────────────────────────────────────────────────────────────────
  startSession: (b: any) =>
    req(`/chat/sessions`, { method: "POST", body: JSON.stringify(b) }),
  listSessions: () => req(`/chat/sessions`),
  getMainConversationPreview: () => req<MainConversationPreview>(`/chat/main/preview`),
  // Unlike preview, this GET can generate and persist a model-written line.
  getMainCheckin: () => req<MainCheckin>(`/chat/main/checkin`, undefined, 30000),
  openMainCheckin: (id: string) =>
    req<{ session_id: string }>(`/chat/main/checkin/${encodeURIComponent(id)}/open`, { method: "POST" }),
  // The server owns canonical-session selection. This endpoint is idempotent:
  // it returns the account's existing conversation and creates the first one
  // only when the account truly has none. The client must not infer identity
  // from legacy `source_card_id` values or create a duplicate itself.
  getOrStartMainSession: () =>
    req(`/chat/sessions`, { method: "POST", body: JSON.stringify({}) }),
  getMessages: (sid: string) => req(`/chat/sessions/${sid}/messages`),
  setChatMessageFeedback: (sid: string, messageId: string, rating: "like" | "dislike") =>
    req<{
      message_id: string;
      rating: "like" | "dislike";
      training_eligible: boolean;
      review_status: "pending" | "approved" | "rejected";
      updated_at: string;
    }>(`/chat/sessions/${encodeURIComponent(sid)}/messages/${encodeURIComponent(messageId)}/feedback`, {
      method: "PUT",
      body: JSON.stringify({ rating }),
    }),
  reportChatMessage: (sid: string, messageId: string, reason: ChatReportReason, note?: string) =>
    req<{ message_id: string; reason: ChatReportReason; reported: true; updated_at: string }>(
      `/chat/sessions/${encodeURIComponent(sid)}/messages/${encodeURIComponent(messageId)}/report`, {
        method: "POST",
        body: JSON.stringify({ reason, note: note?.trim() || null }),
      }),
  // Push writes capture the owning session so an account switch cannot attach
  // an in-flight device registration or cleanup to the next account's JWT.
  registerPushDevice: async (b: PushDeviceRegistration, sessionToken?: string) => {
    const token = sessionToken === undefined ? await getToken() : sessionToken;
    return queuePushWrite(async () => {
      const result = await req<{ device_id: string; active: boolean; updated_at: string }>(
        `/mobile/push-devices`, { method: "POST", body: JSON.stringify(b) }, 12000, token || "",
      );
      // A confirmed upsert transfers the installation to this captured owner.
      forgetPushCleanup(b.installation_id);
      return result;
    });
  },
  deactivatePushDevice: async (installationId: string, sessionToken?: string) => {
    const token = sessionToken === undefined ? await getToken() : sessionToken;
    return deactivatePushInstallation(installationId, token || "");
  },
  listNotifications: (limit = 30) => req<{ items: NotificationHistoryItem[] }>(`/notifications?limit=${Math.max(1, Math.min(100, Math.trunc(Number.isFinite(limit) ? limit : 30)))}`),
  getNotification: (id: string) => req<{ id: string; kind?: string; local_activity_id?: string | null; target?: { kind?: unknown } }>(`/notifications/${encodeURIComponent(id)}`),
  recordRoutedNotificationOpen: (id: string) =>
    req<{ ok: boolean }>("/notifications/" + encodeURIComponent(id) + "/activity-open", { method: "POST" }),
  openNotification: (id: string) =>
    req<OpenedNotification>(`/notifications/${encodeURIComponent(id)}/open`, { method: "POST" }),
  getNotificationPreferences: () => req<NotificationPreferences>("/notifications/preferences"),
  setNotificationPreferences: (patch: Partial<NotificationPreferences>) =>
    req<NotificationPreferences>("/notifications/preferences", {method:"PATCH",body:JSON.stringify(patch)}),
  getLocalActivityPreferences: () => req<ActivityPreferences>("/notifications/local-activities/preferences"),
  setLocalActivityPreferences: (patch: ActivityPreferencesPatch) =>
    req<ActivityPreferences>("/notifications/local-activities/preferences", { method: "PATCH", body: JSON.stringify(patch) }),
  listLocalActivities: (locale: ActivityLocale) =>
    req<LocalActivities>(`/feed/local-activities?locale=${encodeURIComponent(locale)}`, undefined, 45000),
  localActivityEvent: (id: string, event: "source_click" | "registration_click") =>
    req<{ recorded: boolean }>("/feed/local-activities/" + encodeURIComponent(id) + "/events", {
      method: "POST", body: JSON.stringify({ event }),
    }),
  getLocalActivity: (id: string) => req<LocalActivity>(`/feed/local-activities/${encodeURIComponent(id)}`),
  // A model turn can legitimately run past the 12s default. Aborting early
  // doesn't stop the backend, it just makes users resend and stack more work,
  // so this has to stay above the backend's own OpenAI timeout budget.
  sendMessage: (sid: string, b: any) =>
    req(
      `/chat/sessions/${sid}/messages`,
      { method: "POST", body: JSON.stringify(b) },
      CHAT_TIMEOUT_MS,
    ),
  streamMessage,
  // Upload plus transcription of a one-minute clip can pass the 12s default.
  transcribeVoice: (audioBase64: string, locale?: string) =>
    req<{ text: string }>(
      "/chat/transcribe",
      { method: "POST", body: JSON.stringify({ audio_base64: audioBase64, locale }) },
      45000,
    ),

  // ── Tasks ─────────────────────────────────────────────────────────────────
  listTasks: (scope?: "today" | "week") =>
    req(`/tasks${scope ? `?scope=${scope}` : ""}`),
  createTask: (b: any) => req("/tasks", { method: "POST", body: JSON.stringify(b) }),
  updateTask: (id: string, b: any) =>
    req(`/tasks/${id}`, { method: "PATCH", body: JSON.stringify(b) }),
  deleteTask: (id: string) => req(`/tasks/${id}`, { method: "DELETE" }),
  clearCompletedTasks: () => req(`/tasks/clear-completed`, { method: "POST" }),
  taskInsights: () => req(`/tasks/insights`),

  // ── Privacy ───────────────────────────────────────────────────────────────
  getPrivacy: () => req(`/privacy`),
  setPrivacy: (b: any) => req(`/privacy`, { method: "PUT", body: JSON.stringify(b) }),
  wipe: () => req(`/privacy/wipe`, { method: "POST" }),
  // Destructive, owner-bound request. The confirmation/password are supplied
  // only by the dedicated account-deletion screen, never persisted or logged.
  deleteAccount: (password: string, expectedToken: string) =>
    req<DeleteAccountResult>(
      "/auth/account", { method: "DELETE", body: JSON.stringify({ confirmation: "DELETE", password }) },
      45000, expectedToken,
    ),

  deleteAccountWithApple: (apple: AppleCredential, expectedToken: string) =>
    req<DeleteAccountResult>(
      "/auth/account", { method: "DELETE", body: JSON.stringify({ confirmation: "DELETE", apple }) },
      45000, expectedToken,
    ),

  // ── Daily post card ───────────────────────────────────────────────────────
  // The first request of the parent's day builds the card (search + two model
  // calls), so it gets a long timeout; every later request is a row read.
  getDailyPost: (locale?: ResourceLocale): Promise<DailyPostResponse> => {
    const tz = deviceTimeZone();
    const query = [tz ? `tz=${encodeURIComponent(tz)}` : "", locale ? `locale=${encodeURIComponent(locale)}` : ""].filter(Boolean).join("&");
    return req(`/feed/daily-post${query ? `?${query}` : ""}`, undefined, 60000);
  },
  // An earlier card by id, for a care notification that named it.
  getDailyPostById: (id: string, locale?: ResourceLocale): Promise<DailyPostResponse> => {
    const translate = !!locale && aiConsent.getState().status === "allowed";
    const query = locale ? `?locale=${encodeURIComponent(locale)}${translate ? "&translate=1" : ""}` : "";
    return req(`/feed/daily-post/${encodeURIComponent(id)}${query}`, undefined, translate ? 30000 : 12000);
  },
  getDailyVideo: (locale?: ResourceLocale): Promise<DailyVideoResponse> => {
    const tz = deviceTimeZone();
    const query=[tz?`tz=${encodeURIComponent(tz)}`:"",locale?`locale=${encodeURIComponent(locale)}`:""].filter(Boolean).join("&");
    return req(`/feed/daily-video${query?`?${query}`:""}`, undefined, 60000);
  },
  // Saved, owned row only: no generation or summary call on this route.
  getDailyVideoById: (id: string, locale?: ResourceLocale): Promise<DailyVideoResponse> =>
    req(`/feed/daily-video/${encodeURIComponent(id)}${locale?`?locale=${encodeURIComponent(locale)}`:""}`),
  getDailyVideoSummary: (id: string, locale?: ResourceLocale): Promise<{ summary: string }> =>
    req(`/feed/daily-video/${encodeURIComponent(id)}/summary${locale?`?locale=${encodeURIComponent(locale)}`:""}`, undefined, 30000),
  dailyVideoEvent: (id: string, event: "open" | "source_click" | "chat" | "summary_view") =>
    req<{ recorded: boolean }>(`/feed/daily-video/${encodeURIComponent(id)}/events`, {
      method: "POST", body: JSON.stringify({ event }),
    }),
  dailyPostEvent: (id: string, event: "open" | "source_click" | "chat" | "summary_view") =>
    req(`/feed/daily-post/${encodeURIComponent(id)}/events`, {
      method: "POST",
      body: JSON.stringify({ event }),
    }),

  // ── Presence ──────────────────────────────────────────────────────────────
  // keepalive lets the last beat of a closing tab still reach the server.
  heartbeat: (b: {
    visit_id: string | null;
    platform: "web" | "ios" | "android";
  }): Promise<{ visit_id: string | null; disabled: boolean }> =>
    req(`/activity/heartbeat`, { method: "POST", body: JSON.stringify(b), keepalive: true }, 10000),

  // ── Auth ──────────────────────────────────────────────────────────────────
  // Register returns no token: it mails a code, and verifyEmail trades the
  // code for the session. Mail-sending routes get a longer timeout because
  // the server waits on SMTP before answering.
  register: (b: any): Promise<RegisterResult> =>
    req(`/auth/register`, { method: "POST", body: JSON.stringify(b) }, 30000),
  verifyEmail: (b: { email: string; code: string }) =>
    req(`/auth/verify-email`, { method: "POST", body: JSON.stringify(b) }),
  resendVerification: (b: { email: string; language?: string }): Promise<CodeSent> =>
    req(`/auth/resend-verification`, { method: "POST", body: JSON.stringify(b) }, 30000),
  forgotPassword: (b: { email: string; language?: string }): Promise<CodeSent> =>
    req(`/auth/password/forgot`, { method: "POST", body: JSON.stringify(b) }, 30000),
  resetPassword: (b: { email: string; code: string; new_password: string }) =>
    req(`/auth/password/reset`, { method: "POST", body: JSON.stringify(b) }),
  login: (b: any) => req(`/auth/login`, { method: "POST", body: JSON.stringify(b) }, 30000),
  // Google's verified ID token is exchanged for a NURI custom-JWT session.
  // The caller owns CAS installation; a response never changes local identity.
  googleLogin: (b: { credential: string; language?: string }) =>
    req<GoogleLoginResult>(`/auth/google`, { method: "POST", body: JSON.stringify(b) }, 30000),
  appleChallenge: (purpose: AppleChallengePurpose, expectedToken?: string) =>
    req<{ nonce: string }>("/auth/apple/challenge", { method: "POST", body: JSON.stringify({ purpose }) }, 15000, expectedToken),
  appleStatus: () => req<{ enabled: boolean }>("/auth/apple/status", undefined, 15000),
  appleLogin: (b: AppleCredential & { language: string }) =>
    req<AppleLoginResult>("/auth/apple", { method: "POST", body: JSON.stringify(b) }, 30000),
  linkApple: (b: AppleCredential, expectedToken: string) =>
    req<AppleLoginResult>("/auth/apple/link", { method: "POST", body: JSON.stringify(b) }, 30000, expectedToken),
  // Generous timeout: this is the launch check, and it's the request most
  // likely to hit a serverless cold start.
  me: () => req(`/auth/me`, undefined, 30000),
  updateMe: (b: any) => req(`/auth/me`, { method: "PUT", body: JSON.stringify(b) }),

  // Billing (backend/billing.py). Checkout and the Portal are Stripe-hosted:
  // these only return the URL to send the browser to.
  /** Just today's allowance; cheap enough to read on every chat turn. */
  billingUsage: () => {
    const tz = deviceTimeZone();
    return req<BillingUsage>(`/billing/usage${tz ? `?tz=${encodeURIComponent(tz)}` : ""}`);
  },
  /** What NURI remembers about this family; `standing` rows apply to every reply. */
  listMemories: () =>
    req<{ id: string; child_id: string | null; standing: boolean; text: string; updated_at: string | null;
      source?: string; deletable?: boolean; editable_in?: string }[]>(
      `/memories`,
    ),
  forgetMemory: (memoryId: string) =>
    req<void>(`/memories/${encodeURIComponent(memoryId)}`, { method: "DELETE" }),
  billingStatus: () => {
    const tz = deviceTimeZone();
    return req<BillingStatus>(
      `/billing/status${tz ? `?tz=${encodeURIComponent(tz)}` : ""}`, undefined, 20000,
    );
  },
  billingCheckout: (tier: PaidTier, interval: BillingInterval, returnTo: "web" | "app" = "web") =>
    req<{ url: string }>(
      `/billing/checkout`,
      { method: "POST", body: JSON.stringify({ tier, interval, return_to: returnTo }) },
      20000,
    ),
  // Moves an existing member to another paid plan. An upgrade is charged the
  // prorated difference right away; a 402 PAYMENT_FAILED leaves the plan as is.
  billingChange: (tier: PaidTier, interval: BillingInterval) =>
    req<BillingStatus>(
      `/billing/change`,
      { method: "POST", body: JSON.stringify({ tier, interval }) },
      30000,
    ),
  billingPortal: (returnTo: "web" | "app" = "web") =>
    req<{ url: string }>(
      `/billing/portal`,
      { method: "POST", body: JSON.stringify({ return_to: returnTo }) },
      20000,
    ),
};

export type BillingInterval = "month" | "year";
/** Cheapest first. `basic` is every account without a paid subscription. */
export type BillingTier = "basic" | "plus" | "unlimited";
export type PaidTier = Exclude<BillingTier, "basic">;

export type BillingPlan = {
  tier: PaidTier;
  interval: BillingInterval;
  price_id: string;
  unit_amount: number | null;
  currency: string | null;
};

/** Today's chat allowance (backend/quota.py). Spent in tokens, set in
 *  conversation turns of `tokens_per_turn` each. `limit` null = none. */
export type BillingUsage = {
  tier: BillingTier;
  limit: number | null;
  used: number;
  remaining: number | null;
  exhausted: boolean;
  limit_turns: number | null;
  tokens_per_turn: number;
  /** This account has its own allowance (e.g. a sponsored account). */
  override: boolean;
  resets_at: string;
  enforced: boolean;
};

export type BillingStatus = {
  enabled: boolean;
  entitled: boolean;
  tier: BillingTier;
  has_customer: boolean;
  plans: BillingPlan[];
  /** Conversation turns a day per tier; null = unlimited. */
  allowances?: Partial<Record<BillingTier, number | null>>;
  usage?: BillingUsage | null;
  subscription: null | {
    status: string;
    tier?: PaidTier | null;
    interval: BillingInterval | null;
    current_period_end: string | null;
    cancel_at_period_end: boolean;
  };
};

/** Turns left today, or null when the allowance is unlimited. */
export function turnsLeftOf(usage: BillingUsage | null | undefined) {
  if (!usage?.limit_turns) return null;
  const total = usage.limit_turns;
  const left = usage.remaining == null || !usage.tokens_per_turn
    ? total
    : Math.ceil(usage.remaining / usage.tokens_per_turn);
  return { left: Math.max(0, Math.min(left, total)), total };
}
