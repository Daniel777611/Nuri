import { FrostedPressable } from "@/src/uiuxfinal/ButtonMaterial";
import { NuriKeyboardFrame, GlassSurface, NuriText, NuriIcon, IconAction } from "@/src/uiux48/Primitives";
import { VoiceInputBar } from "@/src/uiux48/VoiceInputBar";
import { NuriComposer } from "@/src/uiux48/Composer";
import { ChatAttachmentMenu } from "@/src/uiux48/ChatAttachmentMenu";
import { ChatAttachmentPreview } from "@/src/uiux48/ChatAttachmentPreview";
import type { ChatAttachmentAnchor, ChatDraftAttachment } from "@/src/chatAttachments";
import { CHAT_MAX_ATTACHMENTS, prepareChatAttachment, pickWebChatMediaFiles, releaseChatAttachment, releaseChatPickerAssets } from "@/src/chatMediaInput";
import { useComposerDockInset } from "@/src/uiux48/useComposerDock";
import { FinalChatBubble, FinalText } from "@/src/uiuxfinal/Primitives";
import { NuriAvatar as SceneAvatar } from "@/src/uiux48/Scene";
import { useNuriTheme } from "@/src/uiux48/Theme";
import { readChatDraft, writeChatDraft } from "@/src/uiux48/chatDraft";
import { auth } from "@/src/api";
import { useSafeAreaInsets } from "react-native-safe-area-context";
import { useCallback, useEffect, useRef, type ReactNode } from "react";
import { useAccountState as useState, useAccountScope } from "@/src/useAccountState";
import {
  ActivityIndicator,
  Animated,
  AppState,
  Easing,
  Keyboard,
  KeyboardAvoidingView,
  Modal,
  Platform,
  Pressable,
  ScrollView,
  StyleSheet,
  Text,
  TextInput,
  useWindowDimensions,
  View,
} from "react-native";
import { Stack, useFocusEffect, useLocalSearchParams, useRouter } from "expo-router";
import { SafeAreaView } from "@/src/components/NativeSafeAreaView";
import { useHeaderHeight } from "@react-navigation/elements";
import { Image } from "expo-image";
import { Ionicons } from "@expo/vector-icons";
import { BlurView } from "expo-blur";
import * as ImagePicker from "expo-image-picker";
import * as Clipboard from "expo-clipboard";
import { registerNativeNavigationGuard, type NativeNavigationAction } from "@/src/components/nativeNavigation";
import Toast from "@/src/components/Toast";
import { ChatReportSheet } from "@/src/components/ChatReportSheet";
import { ApiError, api, isStreamUnsupported, type ChatReportReason } from "@/src/api";
import { buildChatMessagePayload } from "@/src/chatClientContext";
import {
  CHAT_BATCH_PHOTO_LIMIT,
  CHAT_BATCH_PHOTO_MAX_DATA_URI_CHARS,
  ChatImageInputError,
} from "@/src/chatImageInput";
import {
  MAX_VOICE_SECONDS,
  VoiceInputError,
  isVoiceInputSupported,
  startVoiceRecording,
  type VoiceRecording,
} from "@/src/chatVoiceInput";
import { colors, radius, spacing, type } from "@/src/theme";
import { useT, translate } from "@/src/i18n";
import { shortResourceSummary } from "@/src/resourceSummary";
import { replySpeechAvailable, speakReply, stopReplySpeech } from "@/src/chatReplySpeech";
import { allowVoice, hasVoicePermission, webAnnaAvailable } from "@/src/webAnna";
import { useAIConsent } from "@/src/useAIConsent";
import { AlphaRealtimeVoiceButton, type SavedVoiceMessage } from "@/src/components/AlphaRealtimeVoiceButton";
import { ChatMediaCarousel } from "@/src/components/ChatMediaCarousel";
import { readChatMedia } from "@/src/replyMedia";

const blurredTaskBackground = require("@/assets/images/tasks-blurred-background.png");

// 对话背景渐变（复刻高保真设计稿的粉紫渐变）
const GRADIENT = ["#C5C8F0", "#F5E6F0"] as const;
const ALPHA_DOCK_TOP_INSET = 19;

// ── Types & mock data ────────────────────────────────────────────────────────
type Msg = {
  id: string;
  role: "ai" | "user";
  text: string;
  created_at?: string;
  image_base64?: string | null;
  images_base64?: string[];
  quick_replies?: string[];
  transition?: any;
  feedback_rating?: "like" | "dislike" | null;
  reported?: boolean;
};

/** `transition.post` on a card marker written when a post notification is opened. */
type DailyPostOnMessage = {
  id: string;
  headline: string;
  takeaways?: string[];
  source_label?: string;
};
type DailyVideoOnMessage = { id: string; title: string; key_points?: string; summary?: string; thumbnail_url?: string; channel?: string };

async function copyChatText(text: string): Promise<void> {
  if (Platform.OS !== "web") {
    await Clipboard.setStringAsync(text);
    return;
  }
  if (globalThis.navigator?.clipboard?.writeText) {
    try {
      await globalThis.navigator.clipboard.writeText(text);
      return;
    } catch {
      // The iOS shell's WKWebView exposes the API but can refuse the write;
      // the selection copy below still works there.
    }
  }
  const doc = globalThis.document;
  if (!doc) throw new Error("clipboard unavailable");
  const input = doc.createElement("textarea");
  input.value = text;
  // iOS only copies a selection it considers editable and on screen, and
  // zooms the page when a field under 16px takes focus.
  input.setAttribute("readonly", "");
  input.contentEditable = "true";
  input.style.position = "fixed";
  input.style.top = "0";
  input.style.left = "0";
  input.style.fontSize = "16px";
  input.style.opacity = "0";
  doc.body.appendChild(input);
  input.focus();
  input.select();
  input.setSelectionRange(0, text.length);
  const copied = doc.execCommand("copy");
  doc.body.removeChild(input);
  if (!copied) throw new Error("copy failed");
}

type MemoryContextItem = {
  category?: string;
  key?: string;
  text: string;
  updated_at?: string;
};

type MemoryContextTransition = {
  kind: "memory_context";
  items?: MemoryContextItem[];
  notice?: string;
};

// ── Sub-component: inline markup ────────────────────────────────────────────
// The model writes **bold** headings, which a plain <Text> renders as literal
// asterisks. Citation markers used to be handled here too; nothing emits them
// any more, and the backend strips any that survive.
//
// Segments are nested <Text>, not <Pressable> or <View>: anything else breaks
// wrapping mid-paragraph.
const MARKUP_RE = /(\*\*[^*\n]+\*\*)/g;

function RichText({ text }: { text: string }) {
  const parts: React.ReactNode[] = [];
  let cursor = 0;
  let match: RegExpExecArray | null;

  MARKUP_RE.lastIndex = 0;
  while ((match = MARKUP_RE.exec(text)) !== null) {
    const token = match[0];
    if (match.index > cursor) parts.push(text.slice(cursor, match.index));
    parts.push(
      <Text key={`b${match.index}`} style={styles.bold}>
        {token.slice(2, -2)}
      </Text>,
    );
    cursor = match.index + token.length;
  }
  if (!parts.length) return <>{text}</>;
  if (cursor < text.length) parts.push(text.slice(cursor));
  return <>{parts}</>;
}

// ── Sub-component: avatar ────────────────────────────────────────────────────
function NuriAvatar({ size = 34 }: { size?: number }) {
  return (
    <View
      style={{
        width: size,
        height: size,
        borderRadius: size / 2,
        backgroundColor: colors.brand,
        alignItems: "center",
        justifyContent: "center",
        flexShrink: 0,
        shadowColor: colors.brand,
        shadowOffset: { width: 0, height: 2 },
        shadowOpacity: 0.3,
        shadowRadius: 4,
        elevation: 3,
      }}
    >
      <Text
        style={{
          color: "#fff",
          fontSize: size * 0.42,
          fontWeight: "800",
          letterSpacing: -0.5,
        }}
      >
        N
      </Text>
    </View>
  );
}

// Restored memories are context supplied to a new conversation, not messages
// that either the parent or NURI previously sent. Keep them visually separate
// from the chat transcript and show only the backend-authored display text;
// category/key are internal provenance used solely for stable React keys.
function MemoryContextCard({ transition }: { transition: MemoryContextTransition }) {
  const { t } = useT();
  const items: MemoryContextItem[] = Array.isArray(transition?.items)
    ? transition.items.flatMap((item: unknown) => {
        if (!item || typeof item !== "object") return [];
        const candidate = item as Partial<MemoryContextItem>;
        const text = typeof candidate.text === "string" ? candidate.text.trim() : "";
        return text
          ? [{
              text,
              category: typeof candidate.category === "string" ? candidate.category : undefined,
              key: typeof candidate.key === "string" ? candidate.key : undefined,
              updated_at:
                typeof candidate.updated_at === "string" ? candidate.updated_at : undefined,
            }]
          : [];
      })
    : [];
  const notice =
    typeof transition?.notice === "string" && transition.notice.trim()
      ? transition.notice.trim()
      : t("这些内容来自已恢复的家庭记忆，不是聊天记录。");

  return (
    <GlassSurface kind="message" contentStyle={{padding:16,gap:8}} style={{marginBottom:8}} testID="chat-memory-context">
      <View style={styles.memoryContextHeader}>
        <NuriText style={{fontSize:17,lineHeight:22,fontWeight:"500"}}>{t("已恢复的家庭记忆")}</NuriText>
      </View>
      <NuriText secondary style={{fontSize:12,lineHeight:16}}>{notice}</NuriText>
      {items.length ? (
        <View style={styles.memoryContextItems}>
          {items.map((item, index) => (
            <View
              key={`${item.category || "memory"}:${item.key || index}`}
              style={styles.memoryContextItem}
              testID={`chat-memory-context-item-${index}`}
            >
              <NuriText style={{flex:1,fontSize:17,lineHeight:26}}>{item.text}</NuriText>
            </View>
          ))}
        </View>
      ) : null}
    </GlassSurface>
  );
}

// ── Main screen ────────────────────────────────────────────────────────────────
type MainChatEntry = {
  failureNotice: ReactNode;
  replaceSessionId: (id: string) => void;
};

export default function ChatDetail({ sessionId, embedded = false, initialDraft, initialAction, onExpand, mainEntry }: { sessionId?:string; embedded?:boolean; initialDraft?:string; initialAction?:"send"|"attach"|"mic"|"focus"; onExpand?:()=>void; mainEntry?:MainChatEntry } = {}) {
  const { generation, capture: captureAccount, current: currentAccount } = useAccountScope();
  const { t, locale } = useT();
  const alphaChatLayout = Platform.OS === "ios" && ["live-alpha", "early-access", "app-store"].includes(process.env.EXPO_PUBLIC_RELEASE_FLAVOR ?? "");
  const alphaPreviewFeatures = Platform.OS === "ios" && process.env.EXPO_PUBLIC_RELEASE_FLAVOR === "live-alpha";
  const { state: voiceConsent } = useAIConsent();
  const attachmentLimit = alphaChatLayout ? CHAT_BATCH_PHOTO_LIMIT : CHAT_MAX_ATTACHMENTS;
  const router = useRouter();
  const headerHeight = useHeaderHeight();
  const [pageHeaderHeight, setPageHeaderHeight] = useState(0);
  const { width: viewportWidth, height: viewportHeight } = useWindowDimensions();
  const phoneWidth = Math.min(viewportWidth, 402);
  const params = useLocalSearchParams<{ id: string }>();
  const id = mainEntry ? sessionId ?? "" : sessionId ?? params.id;
  const replaceEntrySessionId = mainEntry?.replaceSessionId;
  const navigationPath = embedded ? "/" : mainEntry ? "/chats" : `/chat/${id}`;
  // A covered native screen can be reused for another conversation without
  // changing accounts. Bind every async callback to this exact render's route
  // epoch as well as the account epoch, including an A → B → A transition.
  const routeOwnerRef = useRef({ id, generation, version: 0 });
  if (routeOwnerRef.current.id !== id || routeOwnerRef.current.generation !== generation) {
    routeOwnerRef.current = { id, generation, version: routeOwnerRef.current.version + 1 };
  }
  const routeVersion = routeOwnerRef.current.version;
  const capture = useCallback(() => routeOwnerRef.current.version === routeVersion ? captureAccount() : null, [captureAccount, routeVersion]);
  const current = useCallback((ticket: number | null) => routeOwnerRef.current.version === routeVersion && currentAccount(ticket), [currentAccount, routeVersion]);
  const safeInsets = useSafeAreaInsets();
  const safeDockBottom = useComposerDockInset(!embedded);
  const dockBottom = alphaChatLayout && !embedded ? Math.max(12, safeDockBottom - 27) : safeDockBottom;
  const composerRef = useRef<TextInput>(null);
  const launchAction = useRef(initialAction);
  const theme48 = useNuriTheme();
  const [messages, setMessages] = useState<Msg[]>([]);
  const [historyLoadState, setHistoryLoadState] = useState<
    "loading" | "ready" | "error"
  >("loading");
  const loadedHistoryRoute = useRef<number | null>(null);
  const historyRead = useRef(0);
  const [positionedHistoryRoute, setPositionedHistoryRoute] = useState<number | null>(null);
  const ownsAlphaHistory = loadedHistoryRoute.current === routeVersion;
  const [input, setInput] = useState("");
  const inputOrigin = useRef<"typed" | "voice" | undefined>(undefined);
  const editInput = (value: string) => {
    inputOrigin.current = value ? (inputOrigin.current ?? "typed") : undefined;
    setInput(value);
  };
  const [composerSpace,setComposerSpace] = useState<number|undefined>(undefined);
  const initialDraftOwner=useRef(generation);
  const initialDraftUsed=useRef(false);
  const draftWriteScope=useRef<{id:string;generation:number}|null>(null);
  useEffect(() => {
    if(!id)return;
    // Hydrate the bridge before the first write. Otherwise a fresh empty input
    // would erase the draft handed over by the still-mounted Home screen.
    if(draftWriteScope.current?.id!==id||draftWriteScope.current.generation!==generation){draftWriteScope.current={id,generation};return;}
    writeChatDraft(id, input, generation);
  }, [id, input, generation]);
  const [attachments, setAttachments] = useState<ChatDraftAttachment[]>([]);
  const attachmentOwnerRef = useRef<ChatDraftAttachment[]>([]);
  attachmentOwnerRef.current = attachments;
  const attachmentResourcesRef = useRef(new Set<ChatDraftAttachment>());
  const attachmentWorkVersionRef = useRef(0);
  const attachmentWorkInFlightRef = useRef(false);
  const [previewAttachment, setPreviewAttachment] = useState<ChatDraftAttachment | null>(null);
  const [attachmentAnchor, setAttachmentAnchor] = useState<ChatAttachmentAnchor | undefined>(undefined);
  const attachmentAnchorRef = useRef<ChatAttachmentAnchor | undefined>(undefined);
  const composerDockRef = useRef<View>(null);
  const menuDockOffsetRef = useRef<number | null>(null);
  const [imageMenuVisible, setImageMenuVisible] = useState(false);
  const [mediaError,setMediaError]=useState("");
  const [processingImage, setProcessingImage] = useState(false);
  const [voiceState, setVoiceState] = useState<"idle" | "starting" | "recording" | "transcribing">("idle");
  const voicePhaseRef = useRef<typeof voiceState>("idle");
  const [voiceSeconds, setVoiceSeconds] = useState(0);
  // Whether this browser lets us read the mic level; without it the banner
  // falls back to the elapsed-time counter.
  const [voiceMetered, setVoiceMetered] = useState(false);
  const voiceRecordingRef = useRef<VoiceRecording | null>(null);
  const voiceActiveRef = useRef(true);
  const voiceStartVersionRef = useRef(0);
  const voiceStartInFlightRef = useRef(false);
  const readVoiceLevel = useCallback(() => voiceRecordingRef.current?.level() ?? null, []);
  const voiceTimerRef = useRef<ReturnType<typeof setInterval> | null>(null);
  const pendingNativePickerRef = useRef<"camera" | "library" | null>(null);
  const nativePickerInFlightRef = useRef(false);
  const nativePickerFallbackTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const [sending, setSending] = useState(false);
  // Mirrors `sending` for the re-entrancy check: state updates are async, so
  // rapid taps would otherwise all read the stale `false`.
  const sendingRef = useRef(false);
  // A timeout can hide a request that is still finishing on the server. Keep
  // the exact idempotency key with the failed draft so pressing Send again on
  // unchanged content replays that turn instead of starting a second one.
  const failedSendRef = useRef<{
    text: string;
    imageBase64: string | null;
    payload: ReturnType<typeof buildChatMessagePayload>;
  } | null>(null);
  // A parent may tap Back while the SSE turn is still being persisted.  Keep
  // that intent and navigate only after the server returns the durable turn;
  // otherwise Home's NURI preview can read the conversation before it lands.
  const pendingHomeReturnRef = useRef(false);
  const pendingHeaderNavigationRef = useRef<NativeNavigationAction | null>(null);
  const [typing, setTyping] = useState(false);
  // Reply text accumulated from the SSE stream, rendered as a live bubble until
  // the persisted message arrives and replaces it.
  const [streamingText, setStreamingText] = useState("");
  const [toastMsg, setToastMsg] = useState<string | null>(null);
  const [readingReplyId, setReadingReplyId] = useState<string | null>(null);
  const replyPlayback = useRef<{ id: string } | null>(null);
  const [liveVoiceActive, setLiveVoiceActive] = useState(false);
  const liveVoiceActiveRef = useRef(false);
  const stopReadingReply = useCallback(() => {
    if (!replyPlayback.current) return;
    replyPlayback.current = null;
    stopReplySpeech();
    setReadingReplyId(null);
  }, [setReadingReplyId]);
  const changeLiveVoice = useCallback((active: boolean) => {
    liveVoiceActiveRef.current = active;
    setLiveVoiceActive(active);
    if (active) {
      Keyboard.dismiss();
      stopReadingReply();
    }
  }, [setLiveVoiceActive, stopReadingReply]);
  useFocusEffect(useCallback(() => stopReadingReply, [routeVersion, stopReadingReply]));
  useEffect(() => {
    if (!alphaPreviewFeatures) return;
    const listener = AppState.addEventListener("change", state => {
      if (state !== "active") stopReadingReply();
    });
    return () => listener.remove();
  }, [alphaPreviewFeatures, stopReadingReply]);
  useEffect(() => {
    if (voiceConsent.status !== "allowed") stopReadingReply();
  }, [voiceConsent.status, stopReadingReply]);
  const toggleReplySpeech = useCallback(async (message: Msg) => {
    const ticket = capture();
    if (ticket === null || !id || !replySpeechAvailable || message.role !== "ai" || voicePhaseRef.current !== "idle"
        || voiceConsent.status !== "allowed" || liveVoiceActiveRef.current || AppState.currentState !== "active") return;
    if (replyPlayback.current?.id === message.id) {
      stopReadingReply();
      return;
    }
    if (webAnnaAvailable && !hasVoicePermission()) {
      if (!window.confirm(locale === "en"
        ? "Allow Nuri to send the text you choose to play to ElevenLabs for Anna Su speech in this tab? You can disable it in Profile. Requests already sent may finish."
        : translate(locale, "是否允许 Nuri 将你点选朗读的文字发送给 ElevenLabs，用 Anna Su 合成语音？仅本次网页会话有效，可在个人资料中关闭。已发送的请求可能仍会完成。"))) return;
      allowVoice(voiceConsent);
      if (!hasVoicePermission()) return;
    }
    const playback = { id: message.id };
    replyPlayback.current = playback;
    setReadingReplyId(message.id);
    try {
      await speakReply(id, message.id, () => replyPlayback.current === playback && current(ticket) && AppState.currentState === "active");
    } catch {
      if (replyPlayback.current === playback && current(ticket)) {
        setToastMsg(locale === "en" ? "Couldn’t play this reply." : translate(locale, "无法播放这条回复。"));
      }
    } finally {
      if (replyPlayback.current === playback) {
        replyPlayback.current = null;
        if (current(ticket)) setReadingReplyId(null);
      }
    }
  }, [capture, current, id, locale, setReadingReplyId, setToastMsg, stopReadingReply, voiceConsent]);
  const [feedbackSavingIds, setFeedbackSavingIds] = useState<Set<string>>(new Set());
  const feedbackSavingRef = useRef<Set<string>>(new Set());
  const scrollRef = useRef<ScrollView>(null);
  const scrollGeometry = useRef({
    routeVersion,
    viewportHeight: 0,
    contentHeight: null as number | null,
    lastY: null as number | null,
    revealFrame: null as number | null,
  });
  if (scrollGeometry.current.routeVersion !== routeVersion) {
    scrollGeometry.current = { routeVersion, viewportHeight: 0, contentHeight: null, lastY: null, revealFrame: null };
  }
  const scrollToLatest = useCallback((animated=false) => {
    // Native scrollToEnd can choose the horizontal axis when transient content
    // is wider than its viewport. This conversation always scrolls vertically.
    const geometry = scrollGeometry.current;
    const {viewportHeight, contentHeight} = geometry;
    const y = Math.max(0, (contentHeight ?? 0) - viewportHeight);
    const scroll = scrollRef.current;
    if (!alphaChatLayout) {
      scroll?.scrollTo({ x:0, y, animated });
      return;
    }
    if (!scroll || viewportHeight <= 0 || contentHeight === null || geometry.lastY === y) return;
    const initialPlacement = geometry.lastY === null;
    geometry.lastY = y;
    scroll.scrollTo({ x:0, y, animated:false });
    if (initialPlacement) {
      // Position the initial history before revealing it. Subsequent layout
      // events keep the dock anchored without a second delayed animation.
      geometry.revealFrame = requestAnimationFrame(() => {
        geometry.revealFrame = null;
        if (scrollGeometry.current === geometry) setPositionedHistoryRoute(geometry.routeVersion);
      });
    }
  }, [alphaChatLayout, setPositionedHistoryRoute]);
  useEffect(() => {
    const geometry = scrollGeometry.current;
    return () => {
      if (geometry.revealFrame !== null) cancelAnimationFrame(geometry.revealFrame);
    };
  }, [routeVersion]);
  const updateScrollGeometry = (axis: "viewportHeight" | "contentHeight", height: number) => {
    if (scrollGeometry.current.routeVersion !== routeVersion || (alphaChatLayout && !ownsAlphaHistory)) return;
    scrollGeometry.current[axis] = height;
    scrollToLatest();
  };
  const showToast = useCallback((message: string) => {
    setToastMsg(message);
    setTimeout(() => setToastMsg(null), 1800);
  }, [setToastMsg]);

  const copyResponse = useCallback(async (message: Msg) => {
    if (capture() === null) return;
    try {
      await copyChatText(message.text);
      showToast(t("已复制回复"));
    } catch {
      showToast(t("复制失败，请重试"));
    }
  }, [showToast, t, capture]);

  const rateResponse = useCallback(async (message: Msg, rating: "like" | "dislike") => {
    const ticket = capture();
    if (ticket === null) return;
    if (!id || feedbackSavingRef.current.has(message.id) || message.feedback_rating === rating) return;
    const previous = message.feedback_rating ?? null;
    feedbackSavingRef.current.add(message.id);
    setFeedbackSavingIds((current) => new Set(current).add(message.id));
    setMessages((current) => current.map((item) =>
      item.id === message.id ? { ...item, feedback_rating: rating } : item));
    try {
      const saved = await api.setChatMessageFeedback(id, message.id, rating);
      if (!current(ticket)) return;
      setMessages((current) => current.map((item) =>
        item.id === message.id ? { ...item, feedback_rating: saved.rating } : item));
      showToast(t("已记录你的反馈"));
    } catch {
      if (!current(ticket)) return;
      setMessages((current) => current.map((item) =>
        item.id === message.id ? { ...item, feedback_rating: previous } : item));
      showToast(t("反馈保存失败，请重试"));
    } finally {
      setFeedbackSavingIds((current) => {
        const next = new Set(current);
        next.delete(message.id);
        return next;
      });
      if (current(ticket)) feedbackSavingRef.current.delete(message.id);
    }
  }, [id, showToast, t, capture, current, setFeedbackSavingIds, setMessages]);

  const [reportTarget, setReportTarget] = useState<Msg | null>(null);
  const [reportSaving, setReportSaving] = useState(false);
  const submitReport = useCallback(async (reason: ChatReportReason, note: string) => {
    const ticket = capture();
    if (ticket === null || !id || !reportTarget || reportSaving) return;
    const messageId = reportTarget.id;
    setReportSaving(true);
    try {
      await api.reportChatMessage(id, messageId, reason, note);
      if (!current(ticket)) return;
      setMessages((list) => list.map((item) => item.id === messageId ? { ...item, reported: true } : item));
      setReportTarget(null);
      showToast(t("已收到举报，我们会尽快审核"));
    } catch {
      if (current(ticket)) showToast(t("举报提交失败，请重试"));
    } finally {
      if (current(ticket)) setReportSaving(false);
    }
  }, [id, reportTarget, reportSaving, showToast, t, capture, current, setMessages, setReportSaving, setReportTarget]);

  const load = useCallback(async (keepCurrentHistory = false) => {
    const ticket = capture();
    if (ticket === null) return;
    if (!id) return;
    const read = ++historyRead.current;
    const ownsRead = () => historyRead.current === read && current(ticket);
    if (!alphaChatLayout || loadedHistoryRoute.current !== routeVersion) setHistoryLoadState("loading");
    try {
      const msgs = await api.getMessages(id);
      if (!ownsRead()) return;
      if (alphaChatLayout) loadedHistoryRoute.current = routeVersion;
      setMessages(msgs);
      setHistoryLoadState("ready");
    } catch (error) {
      if (!ownsRead() || keepCurrentHistory) return;
      // Old clients could keep a deleted session URL in navigation history.
      // A 404 is safe to heal because the authenticated, idempotent endpoint
      // returns only this account's current canonical conversation.
      if (error instanceof ApiError && error.status === 404) {
        try {
          const session = await api.getOrStartMainSession();
          if (!ownsRead()) return;
          if (session?.id && session.id !== id) {
            if (replaceEntrySessionId) replaceEntrySessionId(session.id);
            else router.replace(`/chat/${session.id}`);
            return;
          }
        } catch {
          if (!ownsRead()) return;
          // Fall through to an explicit retry state; never render fake history.
        }
      }
      setHistoryLoadState("error");
    }
  }, [id, router, capture, current, setMessages, setHistoryLoadState, alphaChatLayout, routeVersion, replaceEntrySessionId]);

  const showSavedTranscript = useCallback((savedSession: string, savedMessages: SavedVoiceMessage[]) => {
    if (savedSession !== id || capture() === null) return;
    setMessages(previous => {
      const existing = new Set(previous.map(message => message.id));
      return [...previous, ...savedMessages.filter(message => !existing.has(message.id))];
    });
    // Display the saved messages immediately while refreshing authoritative
    // history for any transcript items also written by a retry.
    void load(true);
  }, [capture, id, load, setMessages]);

  useFocusEffect(useCallback(() => {
    if (!id) return;
    void load();
    const draft=!initialDraftUsed.current&&initialDraftOwner.current===generation
      ? initialDraft??readChatDraft(id) : readChatDraft(id);
    initialDraftUsed.current=true;
    inputOrigin.current = undefined;
    setInput(draft);
  }, [load,id,setInput,initialDraft,generation]));

  useEffect(() => {
    if (alphaChatLayout) return;
    const timer=setTimeout(() => scrollToLatest(true),100);
    return () => clearTimeout(timer);
  }, [alphaChatLayout, messages, typing, streamingText, scrollToLatest]);

  // Home's daily card is fixed for the day, so a finished turn no longer
  // needs to hand it a refresh nonce; the NURI preview re-reads on focus.
  const returnHome = useCallback(() => {
    if (capture() === null) return;
    router.dismissTo("/(tabs)");
  }, [router, capture]);

  const navigateFromChat = useCallback((action: NativeNavigationAction) => {
    if (capture() === null) return;
    // Back restores the actual source stack (video/post/saved/Home); Home is
    // a separate explicit Tab action. Do not discard the resource context.
    if (action === "back") {
      if (router.canGoBack()) router.back();
      else router.dismissTo("/(tabs)");
    } else if (action === "home") returnHome();
    else router.navigate(({notifications:"/notifications",chat:"/(tabs)/chats",community:"/community",profile:"/(tabs)/profile"}[action]) as never);
  }, [router, capture, returnHome]);

  const requestHomeReturn = useCallback(() => {
    if (capture() === null) return;
    if(voiceRecordingRef.current){showToast(t("请先结束录音，再离开对话。"));return;}
    pendingHeaderNavigationRef.current = null;
    if (sendingRef.current) {
      if (!pendingHomeReturnRef.current) {
        pendingHomeReturnRef.current = true;
        showToast(t("正在保存这轮对话，完成后会自动返回首页"));
      }
      return;
    }
    returnHome();
  }, [returnHome, showToast, t, capture]);

  useFocusEffect(useCallback(() => registerNativeNavigationGuard(navigationPath, (action) => {
    if (capture() === null) return;
    if (action === "home") { requestHomeReturn(); return; }
    if(voiceRecordingRef.current){showToast(locale==="en"?"Finish recording before leaving.":translate(locale, "请先结束录音，再离开对话。"));return;}
    if (sendingRef.current) {
      pendingHomeReturnRef.current = false;
      pendingHeaderNavigationRef.current = action;
      showToast(locale === "en" ? "Saving this reply before leaving…" : translate(locale, "正在保存这轮对话，完成后会离开…"));
    } else {
      navigateFromChat(action);
    }
  }), [navigationPath, locale, requestHomeReturn, navigateFromChat, showToast, capture]));

  const send = async (textOverride?: string, imageBase64?: string | null) => {
    const ticket = capture();
    if (ticket === null) return;
    if (!id || sendingRef.current || attachmentWorkInFlightRef.current || liveVoiceActiveRef.current) return;
    const text = (textOverride ?? input).trim();
    const typed = !!text && textOverride === undefined && inputOrigin.current === "typed";
    const hasVideo = attachments.some(item => item.kind === "video");
    if (!imageBase64 && alphaChatLayout && hasVideo) {
      setMediaError(locale === "en" ? "Videos stay in your draft. Remove them before sending photos to Nuri." : locale === "zh-TW" ? "影片會保留在草稿中。傳送照片給 Nuri 前，請先移除影片。" : "视频会保留在草稿中。向 Nuri 发送照片前，请先移除视频。");
      return;
    }
    if (!imageBase64 && !alphaChatLayout && (attachments.length > 1 || hasVideo)) {
      setMediaError(locale === "en" ? "This test build can send one photo at a time. Multiple photos and videos remain in your draft and have not been sent." : locale === "zh-TW" ? "此測試版暫時只能傳送一張照片。多張照片和影片已保留在草稿中，尚未傳送。" : "此测试版暂时只能发送一张照片。多张照片和视频已保留在草稿中，尚未发送。");
      return;
    }
    const selectedAttachments = attachments;
    const photoData = imageBase64 ? [imageBase64] : attachments.map(item => item.image?.dataUri ?? "");
    if (photoData.some(photo => !photo)) {
      setMediaError(locale === "en" ? "A photo could not be prepared. Remove it and try again." : locale === "zh-TW" ? "有照片無法處理，請移除後再試。" : "有照片无法处理，请移除后再试。");
      return;
    }
    const batch = photoData.length > 1 ? photoData : undefined;
    if (batch && (batch.length > attachmentLimit || batch.some(photo => photo.length > CHAT_BATCH_PHOTO_MAX_DATA_URI_CHARS))) {
      setMediaError(locale === "en" ? "These photos are too large to send together. Try sending fewer photos." : locale === "zh-TW" ? "這批照片太大，請減少照片張數後再試。" : "这批照片太大，请减少照片张数后再试。");
      return;
    }
    // The same validated field carries single photos and batches. An older
    // server rejects a batch before creating a turn instead of sending text
    // without the attachments it did not understand.
    const normalizedImage = batch ? JSON.stringify(batch) : photoData[0] ?? null;
    if (!text && !normalizedImage) return;
    // A transcript may have started a quiet history refresh before the user
    // sent this message. Its snapshot must not replace the optimistic turn.
    historyRead.current += 1;
    inputOrigin.current = undefined;
    setInput("");
    setAttachments([]);
    sendingRef.current = true;
    setSending(true);

    const optimistic: Msg = {
      id: `tmp-${Date.now()}`,
      role: "user",
      text: text || "[图片]",
      created_at: new Date().toISOString(),
      image_base64: photoData[0] ?? null,
      images_base64: batch,
    };
    setMessages((p) => [...p, optimistic]);

    setTyping(true);
    const failedSend = failedSendRef.current;
    const payload = failedSend
      && failedSend.text === text
      && failedSend.imageBase64 === normalizedImage
      ? failedSend.payload
      : { ...buildChatMessagePayload(text, normalizedImage, locale), ...(typed ? { input_method: "typed" as const } : {}), ...(alphaPreviewFeatures ? { compare_products: true, include_media: true } : {}) };
    if (payload !== failedSend?.payload) failedSendRef.current = null;
    try {
      let res;
      try {
        res = await api.streamMessage(id, payload, (chunk) => {
          if (!current(ticket)) return;
          // The first token replaces the pending reply with the live bubble.
          setTyping(false);
          setStreamingText((prev) => prev + chunk);
        });
      } catch (err) {
        if (!current(ticket)) return;
        if (!isStreamUnsupported(err)) throw err;
        // The stream never started, so nothing was persisted — the plain
        // endpoint can serve this turn instead.
        setTyping(true);
        res = await api.sendMessage(id, payload);
      }
      if (!current(ticket)) return;
      setMessages((p) => [
        ...p.filter((m) => m.id !== optimistic.id),
        res.user_message,
        ...res.ai_messages,
      ]);
      failedSendRef.current = null;
      selectedAttachments.forEach(item => {
        releaseChatAttachment(item);
        attachmentResourcesRef.current.delete(item);
      });
      if (pendingHeaderNavigationRef.current) {
        const action=pendingHeaderNavigationRef.current;
        pendingHeaderNavigationRef.current = null;
        navigateFromChat(action);
      } else if (pendingHomeReturnRef.current) {
        pendingHomeReturnRef.current = false;
        returnHome();
      }
    } catch {
      if (!current(ticket)) return;
      // Mid-stream failures may have already persisted the user message, so
      // preserve both the draft and its stable key. An unchanged retry then
      // asks the backend to replay the same durable turn rather than generating
      // a second response while the first request may still be running.
      failedSendRef.current = { text, imageBase64: normalizedImage, payload };
      if (text) setInput(text);
      if (selectedAttachments.length) setAttachments(selectedAttachments);
      setMessages((p) => p.filter((m) => m.id !== optimistic.id));
      pendingHomeReturnRef.current = false;
      pendingHeaderNavigationRef.current = null;
      showToast(t("发送失败，请重试"));
      await load().catch(() => {});
    } finally {
      if (current(ticket)) {
        setStreamingText("");
        setTyping(false);
        setSending(false);
        sendingRef.current = false;
      }
    }
  };

  const clearVoiceTimer = useCallback(() => {
    if (voiceTimerRef.current) {
      clearInterval(voiceTimerRef.current);
      voiceTimerRef.current = null;
    }
  }, []);

  useEffect(() => {
    attachmentWorkVersionRef.current++;
    attachmentWorkInFlightRef.current = false;
    setProcessingImage(false);
    attachmentResourcesRef.current.forEach(releaseChatAttachment);
    attachmentResourcesRef.current.clear();
    attachmentOwnerRef.current = [];
    setAttachments([]);
    setPreviewAttachment(null);
    setSending(false);
    setTyping(false);
    setStreamingText("");
    sendingRef.current = false;
    failedSendRef.current = null;
    pendingHomeReturnRef.current = false;
    pendingHeaderNavigationRef.current = null;
    feedbackSavingRef.current.clear();
    pendingNativePickerRef.current = null;
    if (nativePickerFallbackTimerRef.current) clearTimeout(nativePickerFallbackTimerRef.current);
    voiceStartVersionRef.current++;
    clearVoiceTimer();
    voiceRecordingRef.current?.cancel();
    voiceRecordingRef.current = null;
    voicePhaseRef.current = "idle";
  }, [generation, id, clearVoiceTimer]);

  // Stack keeps covered screens mounted. Blur, background, and a late
  // permission result must all release the microphone and reset the controls.
  useFocusEffect(useCallback(() => {
    voiceActiveRef.current = true;
    return () => {
      voiceActiveRef.current = false;
      voiceStartVersionRef.current += 1;
      clearVoiceTimer();
      voiceRecordingRef.current?.cancel();
      voiceRecordingRef.current = null;
      voicePhaseRef.current = "idle";
      setVoiceState("idle");
      setVoiceSeconds(0);
      setImageMenuVisible(false);setMediaError("");
      setPreviewAttachment(null);
      pendingNativePickerRef.current = null;
    };
  }, [clearVoiceTimer, setVoiceState, setVoiceSeconds]));

  useEffect(() => {
    const subscription = AppState.addEventListener("change", (state) => {
      if (state === "active") return;
      // iOS briefly becomes inactive while asking for microphone permission.
      // There is no recorder yet; the adapter checks foreground state before
      // recording. A real background transition or screen blur still cancels.
      if (state === "inactive" && voiceStartInFlightRef.current && !voiceRecordingRef.current) return;
      voiceStartVersionRef.current += 1;
      clearVoiceTimer();
      voiceRecordingRef.current?.cancel();
      voiceRecordingRef.current = null;
      voicePhaseRef.current = "idle";
      setVoiceState("idle");
      setVoiceSeconds(0);
    });
    return () => subscription.remove();
  }, [clearVoiceTimer, setVoiceState, setVoiceSeconds]);

  const explainVoiceError = (error: unknown) => {
    const code = error instanceof VoiceInputError ? error.code : "failed";
    setMediaError(code==="permission_denied"?(locale==="en"?"Microphone access was not granted. You can use text instead.":translate(locale, "麦克风权限未获允许，可以改用文字。")):locale==="en"?"Voice input was not confirmed. Please retry or use text.":translate(locale, "语音输入未确认成功，请重试或改用文字。"));
    if (code === "unsupported") showToast(t("当前浏览器不支持语音输入"));
    else if (code === "permission_denied") showToast(t("需要麦克风权限才能语音输入，请在系统设置中允许"));
    else if (code === "no_microphone") showToast(t("没有找到可用的麦克风"));
    else if (code === "too_short") showToast(t("说话时间太短"));
    else showToast(t("语音识别失败，请重试"));
  };

  const stopVoice = async (intent: "draft" | "send" = "draft") => {
    const ticket = capture();
    if (ticket === null) return;
    const recording = voiceRecordingRef.current;
    if (!recording) return;
    const version = voiceStartVersionRef.current;
    voiceRecordingRef.current = null;
    clearVoiceTimer();
    voicePhaseRef.current = "transcribing";
    setVoiceState("transcribing");
    try {
      const clip = await recording.stop();
      if (!current(ticket) || !voiceActiveRef.current || version !== voiceStartVersionRef.current) return;
      const { text } = await api.transcribeVoice(clip, locale);
      if (!current(ticket) || !voiceActiveRef.current || version !== voiceStartVersionRef.current) return;
      const spoken = (text || "").trim();
      if (!spoken) {
        setMediaError(locale==="en"?"No speech was recognized. Please retry.":translate(locale, "没有听清，请再说一次。"));
        showToast(t("没有听清，请再说一次"));
        return;
      }
      // Recording locks the editor; append to the exact draft that was visible
      // when Stop/Send was tapped. Never send from a React state updater.
      const draft = input.trim() ? `${input.trimEnd()} ${spoken}` : spoken;
      inputOrigin.current = "voice";
      setInput(draft);
      setMediaError("");
      if (intent === "send") {
        voicePhaseRef.current = "idle";
        setVoiceState("idle");
        await send(draft);
      }
    } catch (error) {
      if (current(ticket) && voiceActiveRef.current && version === voiceStartVersionRef.current) explainVoiceError(error);
    } finally {
      if (current(ticket) && voiceActiveRef.current && version === voiceStartVersionRef.current) {
        voicePhaseRef.current = "idle";
        setVoiceState("idle");
        setVoiceSeconds(0);
      }
    }
  };

  const cancelVoice = () => {
    voiceStartVersionRef.current += 1;
    clearVoiceTimer();
    voiceRecordingRef.current?.cancel();
    voiceRecordingRef.current = null;
    voicePhaseRef.current = "idle";
    setVoiceState("idle");
    setVoiceSeconds(0);
  };

  const startVoice = async () => {
    const ticket = capture();
    if (ticket === null) return;
    if (voicePhaseRef.current !== "idle" || voiceStartInFlightRef.current || liveVoiceActiveRef.current || sendingRef.current || processingImage || nativePickerInFlightRef.current || historyLoadState !== "ready") return;
    stopReadingReply();
    if (!isVoiceInputSupported()) {
      setMediaError(locale==="en"?"Voice input is unavailable on this device. Use text instead.":translate(locale, "此设备暂不支持语音输入，可以改用文字。"));
      showToast(t(Platform.OS === "web" ? "当前浏览器不支持语音输入" : "语音输入功能即将上线"));
      return;
    }
    setMediaError("");
    Keyboard.dismiss();
    voicePhaseRef.current = "starting";
    setVoiceState("starting");
    voiceStartInFlightRef.current = true;
    const version = ++voiceStartVersionRef.current;
    try {
      const recording = await startVoiceRecording();
      if (!current(ticket) || !voiceActiveRef.current || version !== voiceStartVersionRef.current) {
        recording.cancel();
        return;
      }
      voiceRecordingRef.current = recording;
    } catch (error) {
      if (!current(ticket) || !voiceActiveRef.current || version !== voiceStartVersionRef.current) return;
      setVoiceState("idle");
      voicePhaseRef.current = "idle";
      explainVoiceError(error);
      return;
    } finally {
      voiceStartInFlightRef.current = false;
    }
    setVoiceSeconds(0);
    setVoiceMetered(voiceRecordingRef.current.level() !== null);
    setVoiceState("recording");
    voicePhaseRef.current = "recording";
    setMediaError("");
    const startedAt = Date.now();
    voiceTimerRef.current = setInterval(() => {
      const seconds = Math.floor((Date.now() - startedAt) / 1000);
      setVoiceSeconds(seconds);
      if (seconds >= MAX_VOICE_SECONDS) void stopVoice();
    }, 250);
  };

  const explainImageError = (error: unknown) => {
    if (error instanceof ChatImageInputError && error.code === "too_large") {
      showToast(locale === "en" ? "This file is too large. Choose a smaller file." : translate(locale, "文件过大，请选择小一些的照片或视频。"));
      return;
    }
    if (error instanceof ChatImageInputError && error.code === "unsupported") {
      showToast(locale === "en" ? "This media format cannot be opened." : translate(locale, "无法打开这个媒体格式，请重新选择。"));
      return;
    }
    showToast(locale === "en" ? "Could not prepare this media. Please try again." : translate(locale, "媒体准备失败，请重试。"));
  };

  const acceptPickerResult = async (result: ImagePicker.ImagePickerResult, ticket = capture()) => {
    if (result.canceled || !result.assets?.length) return;
    if (!current(ticket) || !voiceActiveRef.current || attachmentWorkInFlightRef.current) {
      releaseChatPickerAssets(result.assets);
      return;
    }
    const remaining = attachmentLimit - attachmentOwnerRef.current.length;
    if (remaining <= 0) { releaseChatPickerAssets(result.assets); return; }
    const version = ++attachmentWorkVersionRef.current;
    attachmentWorkInFlightRef.current = true;
    setProcessingImage(true);
    const prepared: ChatDraftAttachment[] = [];
    try {
      // Bound and serialize image decoding/video thumbnails; never create ten
      // full-resolution bitmaps at once. Nothing uploads on selection.
      for (const asset of result.assets.slice(0, remaining)) {
        if (!current(ticket) || !voiceActiveRef.current || version !== attachmentWorkVersionRef.current) return;
        const attachment = await prepareChatAttachment(asset, alphaChatLayout ? { compactBatchPhoto:true } : undefined);
        prepared.push(attachment);
      }
      if (!current(ticket) || !voiceActiveRef.current || version !== attachmentWorkVersionRef.current) return;
      const committed = prepared.slice();
      committed.forEach(item => attachmentResourcesRef.current.add(item));
      setAttachments(previous => [...previous, ...committed]);
      attachmentOwnerRef.current = [...attachmentOwnerRef.current, ...committed];
      prepared.length = 0; // Resources are now owned by this account's draft.
      setMediaError("");
    } catch (error) {
      if (!current(ticket)) return;
      explainImageError(error);
    } finally {
      prepared.forEach(releaseChatAttachment);
      releaseChatPickerAssets(result.assets);
      if (current(ticket) && version === attachmentWorkVersionRef.current) {
        attachmentWorkInFlightRef.current = false;
        setProcessingImage(false);
      }
    }
  };

  const openNativePicker = async (source: "camera" | "library") => {
    const ticket = capture();
    if (ticket === null || !voiceActiveRef.current || nativePickerInFlightRef.current) return;
    nativePickerInFlightRef.current = true;
    try {
      if (source === "camera") {
        const permission = await ImagePicker.requestCameraPermissionsAsync();
        if (!current(ticket)) return;
        if (!permission.granted) {
          showToast(t("需要相机权限才能拍照，请在系统设置中允许"));
          return;
        }
        await acceptPickerResult(await ImagePicker.launchCameraAsync({
          mediaTypes: ["images", "videos"],
          cameraType: ImagePicker.CameraType.back,
          allowsEditing: false,
          base64: false,
          exif: false,
          quality: 0.68,
          videoMaxDuration: 120,
        }), ticket);
        return;
      }

      // iOS PHPicker grants access only to the selected media. Broad Photo
      // Library authorization is not needed for this system selection UI.
      await acceptPickerResult(await ImagePicker.launchImageLibraryAsync({
        mediaTypes: ["images", "videos"],
        allowsEditing: false,
        allowsMultipleSelection: true,
        selectionLimit: Math.max(1, attachmentLimit - attachmentOwnerRef.current.length),
        orderedSelection: true,
        base64: false,
        exif: false,
        quality: 0.78,
      }), ticket);
    } catch {
      if (!current(ticket)) return;
      showToast(t(source === "camera" ? "无法打开相机，请重试" : "无法读取图片，请重试"));
    } finally {
      nativePickerInFlightRef.current = false;
    }
  };

  const flushNativePicker = () => {
    const source = pendingNativePickerRef.current;
    if (!source) return;
    pendingNativePickerRef.current = null;
    if (nativePickerFallbackTimerRef.current) {
      clearTimeout(nativePickerFallbackTimerRef.current);
      nativePickerFallbackTimerRef.current = null;
    }
    void openNativePicker(source);
  };

  const deferNativePickerUntilModalCloses = (source: "camera" | "library") => {
    if (capture() === null || pendingNativePickerRef.current || nativePickerInFlightRef.current) return;
    pendingNativePickerRef.current = source;
    setImageMenuVisible(false);
    // onDismiss is reliable on iOS. Android does not consistently emit it for
    // every RN Modal implementation, so use a guarded fallback after the fade.
    if (Platform.OS === "android") {
      nativePickerFallbackTimerRef.current = setTimeout(flushNativePicker, 350);
    }
  };

  const openSafeWebPicker = async (source: "camera" | "library") => {
    const ticket = capture();
    if (ticket === null || nativePickerInFlightRef.current) return;
    nativePickerInFlightRef.current = true;
    try {
      // This stays in the user's icon press stack, so browsers retain their
      // chooser gesture. Validate raw files before allocating image surfaces.
      const pendingAssets = pickWebChatMediaFiles(source, CHAT_MAX_ATTACHMENTS - attachmentOwnerRef.current.length);
      setImageMenuVisible(false);
      const assets = await pendingAssets;
      if (assets.length) await acceptPickerResult({ canceled: false, assets }, ticket);
    } catch (error) {
      if (!current(ticket)) return;
      explainImageError(error);
    } finally {
      nativePickerInFlightRef.current = false;
    }
  };

  const takePhoto = () => {
    if (Platform.OS === "web") {
      void openSafeWebPicker("camera");
      return;
    }
    deferNativePickerUntilModalCloses("camera");
  };

  const choosePhoto = () => {
    if (Platform.OS === "web") {
      void openSafeWebPicker("library");
      return;
    }
    deferNativePickerUntilModalCloses("library");
  };

  const refreshAttachmentAnchor = () => {
    composerDockRef.current?.measureInWindow((x, y, _width, height) => {
      if (capture() === null) return;
      const previous = attachmentAnchorRef.current;
      const anchor = {
        x: Math.max(8, Math.min(viewportWidth - 68, previous?.x ?? x + (embedded ? 0 : 24) + 3)),
        y: Math.max(safeInsets.top + 116, y + (menuDockOffsetRef.current ?? height - dockBottom - (height - dockBottom > 80 ? 64 : 60))),
        width: 60, height: 60,
      };
      attachmentAnchorRef.current = anchor;
      setAttachmentAnchor(anchor);
    });
  };

  const openImageInput = (anchor?: ChatAttachmentAnchor) => {
    if (capture() === null || !voiceActiveRef.current || voicePhaseRef.current !== "idle" || sendingRef.current || processingImage || nativePickerInFlightRef.current || historyLoadState !== "ready") return;
    if (attachmentOwnerRef.current.length >= attachmentLimit) {
      showToast(locale === "en" ? `You can add up to ${attachmentLimit} items to this draft.` : locale === "zh-TW" ? `本次草稿最多可加入 ${attachmentLimit} 個附件。` : `本次草稿最多添加 ${attachmentLimit} 个附件。`);
      return;
    }
    setMediaError("");
    const initialAnchor = anchor ?? { x: embedded ? 8 : 27, y: viewportHeight - dockBottom - 60, width: 60, height: 60 };
    attachmentAnchorRef.current = initialAnchor;
    setAttachmentAnchor(initialAnchor);
    menuDockOffsetRef.current = null;
    if (anchor) composerDockRef.current?.measureInWindow((_x, y, _width, height) => {
      // An expanded editor's action was measured in its just-dismissed Modal,
      // not the underlying dock. Use the current dock for that handoff.
      if (anchor.y >= y - 8 && anchor.y <= y + height) menuDockOffsetRef.current = anchor.y - y;
    });
    Keyboard.dismiss();
    setImageMenuVisible(true);
  };

  const removeAttachment = (attachmentId: string) => {
    if (capture() === null || sendingRef.current || attachmentWorkInFlightRef.current) return;
    const item = attachmentOwnerRef.current.find(attachment => attachment.id === attachmentId);
    if (!item) return;
    if (previewAttachment?.id === attachmentId) setPreviewAttachment(null);
    releaseChatAttachment(item);
    attachmentResourcesRef.current.delete(item);
    attachmentOwnerRef.current = attachmentOwnerRef.current.filter(attachment => attachment.id !== attachmentId);
    setAttachments(previous => previous.filter(attachment => attachment.id !== attachmentId));
    setMediaError("");
  };

  useEffect(() => {
    if (!imageMenuVisible || Platform.OS === "web") return;
    const listener = Keyboard.addListener("keyboardDidHide", refreshAttachmentAnchor);
    return () => listener.remove();
  }, [imageMenuVisible, dockBottom]);

  useEffect(() => () => {
    attachmentWorkVersionRef.current++;
    attachmentResourcesRef.current.forEach(releaseChatAttachment);
    attachmentResourcesRef.current.clear();
    if (nativePickerFallbackTimerRef.current) {
      clearTimeout(nativePickerFallbackTimerRef.current);
    }
  }, []);

  useEffect(() => {
    if (Platform.OS !== "android") return;
    let active = true;
    void ImagePicker.getPendingResultAsync()
      .then((result) => {
        if (active && result && "canceled" in result) {
          void acceptPickerResult(result);
        }
      })
      .catch(() => {});
    return () => {
      active = false;
    };
    // Recovery is intentionally a one-time mount operation. The latest
    // acceptPickerResult implementation is sufficient for the recovered file.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);
  useEffect(() => {
    if (historyLoadState !== "ready" || !launchAction.current) return;
    if(initialDraftOwner.current!==generation){launchAction.current=undefined;return;}
    const action = launchAction.current;
    launchAction.current = undefined;
    if (action === "send" && initialDraft?.trim()) void send(initialDraft);
    else if (action === "attach") openImageInput();
    else if (action === "mic") void startVoice();
    else composerRef.current?.focus();
  }, [historyLoadState, id]);
  const entryFailureNotice = mainEntry?.failureNotice;
  const alphaHistoryLoading = alphaChatLayout && !entryFailureNotice
    && historyLoadState !== "error" && positionedHistoryRoute !== routeVersion;
  const content = <View testID="chat-content" style={{flex:1,minHeight:0,width:"100%",minWidth:0,maxWidth:"100%"}} onLayout={e=>{const next=e.nativeEvent.layout.height;setComposerSpace(previous=>previous===next?previous:next);}}>
    {!embedded ? <Stack.Screen options={{ gestureEnabled: !sending }} /> : null}
    <ScrollView
      key={alphaChatLayout ? `${routeVersion}:${ownsAlphaHistory}` : undefined}
      ref={scrollRef}
      horizontal={false}
      directionalLockEnabled
      alwaysBounceHorizontal={false}
      style={{flex:1,minHeight:0,width:"100%",minWidth:0,maxWidth:"100%",opacity:alphaHistoryLoading?0:1}}
      accessibilityElementsHidden={alphaHistoryLoading}
      contentContainerStyle={{width:"100%",minWidth:0,maxWidth:"100%",paddingHorizontal:embedded?0:24,paddingTop:embedded?0:8,paddingBottom:16,gap:16}}
      keyboardShouldPersistTaps="handled"
      keyboardDismissMode="interactive"
      onLayout={e=>updateScrollGeometry("viewportHeight",e.nativeEvent.layout.height)}
      onContentSizeChange={(_width,height)=>updateScrollGeometry("contentHeight",height)}
      testID="chat-scroll"
    >
      {!alphaChatLayout&&historyLoadState==="loading"?<View testID="chat-history-loading"><ActivityIndicator /><NuriText secondary>{t("正在加载对话…")}</NuriText></View>:null}
      {entryFailureNotice}
      {id && historyLoadState==="error" ? <Pressable onPress={()=>void load()} style={{minHeight:44}} testID="chat-history-retry"><NuriText>{t("对话未能打开，点此重试")}</NuriText></Pressable>:null}
      {(!alphaChatLayout||ownsAlphaHistory)&&messages.map(m=><MessageBubble key={m.id} msg={m} alphaLayout={alphaChatLayout} mediaEnabled={alphaPreviewFeatures} onOpenMedia={stopReadingReply} actionsEnabled={!m.id.startsWith("tmp-")} feedbackSaving={feedbackSavingIds.has(m.id)} onCopy={copyResponse} onFeedback={rateResponse} onReport={setReportTarget} onSpeak={replySpeechAvailable && voiceState === "idle" && !liveVoiceActive && voiceConsent.status === "allowed" ? toggleReplySpeech : undefined} speaking={readingReplyId === m.id} />)}
      {streamingText?<MessageBubble msg={{id:"__streaming__",role:"ai",text:streamingText}} alphaLayout={alphaChatLayout} actionsEnabled={false} />:null}
      {typing?(alphaChatLayout?<PendingReply />:<TypingDots />):null}
    </ScrollView>
    {alphaHistoryLoading?<View testID="chat-history-loading" pointerEvents="none" style={{position:"absolute",top:embedded?0:8,left:embedded?0:24,right:embedded?0:24}}>
      <ActivityIndicator />
      <NuriText secondary accessibilityLiveRegion="polite">{t("正在加载对话…")}</NuriText>
    </View>:null}
    <View ref={composerDockRef} collapsable={false} testID="chat-composer-dock" style={{width:"100%",alignSelf:"stretch",minWidth:0,maxWidth:"100%",flexShrink:0,paddingHorizontal:embedded?0:alphaChatLayout?18:24,paddingTop:alphaChatLayout?ALPHA_DOCK_TOP_INSET:0,paddingBottom:!alphaChatLayout&&voiceState!=="idle"&&!embedded?Math.max(114,dockBottom):dockBottom}}>
      {alphaChatLayout?<View testID="chat-composer-backdrop" pointerEvents="none" accessibilityElementsHidden importantForAccessibility="no-hide-descendants" style={StyleSheet.absoluteFill}>
        <BlurView style={StyleSheet.absoluteFill} tint={theme48.night?"dark":"light"} intensity={18} />
        <View style={[StyleSheet.absoluteFill,{backgroundColor:theme48.night?"rgba(53,41,66,.28)":"rgba(255,255,255,.25)"}]} />
      </View>:null}
      {processingImage?<View style={{padding:12}} testID="chat-image-processing"><ActivityIndicator /><NuriText secondary>{locale==="en"?"Preparing media…":translate(locale,"正在准备照片和视频…")}</NuriText></View>:null}
      {voiceState!=="idle"?<View style={alphaChatLayout?styles.alphaVoiceDock:null}><VoiceInputBar phase={voiceState} seconds={voiceSeconds} metered={voiceMetered} level={readVoiceLevel} onCancel={cancelVoice} onStop={()=>void stopVoice("draft")} onSend={()=>void stopVoice("send")} /></View>:
        <View style={{ flexDirection: "row", alignItems: "flex-end", gap: 8 }}>
          <View style={{ flex: 1, minWidth: 0 }}>
            <NuriComposer value={input} onChangeText={editInput} availableHeight={composerSpace} growWithText={alphaChatLayout} hideNativeKeyboardAccessory={alphaChatLayout} inputRef={composerRef} onSend={()=>void send()} onAttach={openImageInput} onMic={()=>void startVoice()} busy={sending||processingImage} disabled={liveVoiceActive||!id||historyLoadState!=="ready"||alphaChatLayout&&!ownsAlphaHistory} hasAttachment={attachments.length>0} attachments={attachments} onRemoveAttachment={removeAttachment} onPreviewAttachment={attachment=>{if(capture()!==null&&!sendingRef.current&&!attachmentWorkInFlightRef.current){Keyboard.dismiss();setPreviewAttachment(attachment);}}} testID={embedded?"home-chat":"chat"} />
          </View>
          {alphaPreviewFeatures ? (
            <AlphaRealtimeVoiceButton key={routeVersion} locale={locale} allowed={voiceConsent.status === "allowed"}
              disabled={!id || sending || processingImage || historyLoadState !== "ready" || !ownsAlphaHistory}
              sessionId={typeof id === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(id) ? id : undefined}
              onActiveChange={changeLiveVoice} onTranscriptSaved={showSavedTranscript} />
          ) : null}
        </View>}
      {mediaError?<View style={{flexDirection:"row",alignItems:"center",gap:8,paddingTop:8}} testID="chat-media-error"><NuriText accessibilityLiveRegion="assertive" style={{flex:1}}>{mediaError}</NuriText><IconAction name="close" label={t("关闭")} onPress={()=>setMediaError("")} /></View>:null}
    </View>
      <Modal visible={imageMenuVisible} transparent animationType="fade" onShow={refreshAttachmentAnchor} onRequestClose={()=>setImageMenuVisible(false)} onDismiss={flushNativePicker}>
        <View style={{flex:1}} testID="chat-attachment-overlay">
          <Pressable style={StyleSheet.absoluteFill} accessibilityRole="button" accessibilityLabel={t("取消")} onPress={()=>setImageMenuVisible(false)} />
          <ChatAttachmentMenu anchor={attachmentAnchor} onCamera={takePhoto} onLibrary={choosePhoto} onDismiss={()=>setImageMenuVisible(false)} />
        </View>
      </Modal>
      <ChatAttachmentPreview attachment={previewAttachment} onClose={()=>setPreviewAttachment(null)} />
      <ChatReportSheet visible={!!reportTarget} busy={reportSaving} onClose={()=>setReportTarget(null)} onSubmit={(reason,note)=>void submitReport(reason,note)} />
    <Toast message={toastMsg} />
  </View>;
  return embedded ? content : <NuriKeyboardFrame>{content}</NuriKeyboardFrame>;
}

// ── Sub-component: message bubble (text, image, transitions) ────────────────
function MessageBubble({
  msg,
  alphaLayout,
  mediaEnabled,
  actionsEnabled = true,
  feedbackSaving = false,
  onCopy,
  onFeedback,
  onReport,
  onSpeak,
  onOpenMedia,
  speaking = false,
}: {
  msg: Msg;
  alphaLayout?: boolean;
  mediaEnabled?: boolean;
  actionsEnabled?: boolean;
  feedbackSaving?: boolean;
  onCopy?: (message: Msg) => void;
  onFeedback?: (message: Msg, rating: "like" | "dislike") => void;
  onReport?: (message: Msg) => void;
  onSpeak?: (message: Msg) => void;
  onOpenMedia?: () => void;
  speaking?: boolean;
}) {
  const { t, locale } = useT();
  const palette = useNuriTheme();
  const [actionsVisible,setActionsVisible] = useState(false);
  const router = useRouter();
  const { capture } = useAccountScope();
  const isAI = msg.role === "ai";
  const media = mediaEnabled && (!isAI || actionsEnabled) ? readChatMedia(msg, locale) : null;
  const hasMedia = Boolean(media?.items.length);
  // A featured post NURI brought in from a tapped notification: the marker is
  // also NURI's message, and the post rides on it as a card.
  const post: DailyPostOnMessage | null =
    msg.transition?.kind === "card_opened" && msg.transition.post?.id ? msg.transition.post : null;
  const video: DailyVideoOnMessage | null =
    msg.transition?.kind === "card_opened" && msg.transition.video?.id ? msg.transition.video : null;
  const postHeadline = post ? shortResourceSummary(post.headline, 110) : null;
  const postPreview = post && Array.isArray(post.takeaways) ? shortResourceSummary(post.takeaways.slice(0, 2), 220) : null;
  const videoPreview = video ? shortResourceSummary(video.key_points, 220) || shortResourceSummary(video.summary, 220) : null;

  if (msg.transition?.kind === "memory_context") {
    return <MemoryContextCard transition={msg.transition as MemoryContextTransition} />;
  }

  // A parent opened a feed card. There is only ever one conversation, so this
  // marks where the subject changed instead of the card getting a chat of its
  // own. It carries no text — it is a separator, not something anyone said —
  // and without this branch it would render as an empty bubble.
  if (msg.transition?.kind === "card_opened" && !post && !video) {
    return (
      <View style={styles.cardDivider} testID="chat-card-divider">
        <View style={styles.cardDividerLine} />
        <View style={styles.cardDividerLabel}>
          <Ionicons name="bookmark-outline" size={13} color={colors.brand} />
          <Text style={styles.cardDividerText} numberOfLines={1}>
            {msg.transition.title || t("学习胶囊")}
          </Text>
        </View>
        <View style={styles.cardDividerLine} />
      </View>
    );
  }

  // Historical task/medical transitions remain server data, not new UI actions.
  // Never display invented hospital names, distances or phone numbers.
  if ((msg.transition?.kind === "task_card" || msg.transition?.kind === "hospital_card") && !msg.text) return null;

  const responseActions = <>
    {isAI && actionsEnabled && onSpeak && msg.text.trim() ? (
      <View style={{ flexDirection: "row", alignItems: "center", alignSelf: "flex-start", marginTop: 4 }}>
        <Pressable
        onPress={() => onSpeak(msg)}
        style={styles.responseAction}
        accessibilityRole="button"
        accessibilityLabel={locale === "en" ? (speaking ? "Stop reading" : "Read reply aloud with AI voice") : translate(locale, speaking ? "停止朗读" : "用 AI 语音朗读回复")}
        accessibilityState={{ selected: speaking }}
        testID={`chat-speech-${msg.id}`}
      >
        <Ionicons name={speaking ? "stop-circle-outline" : "volume-medium-outline"} size={20} color={speaking ? colors.brand : colors.onSurfaceTertiary} />
        </Pressable>
        {speaking ? <NuriText secondary>{locale === "en" ? "AI voice" : translate(locale, "AI 语音")}</NuriText> : null}
      </View>
    ) : null}
    {isAI && actionsVisible && actionsEnabled && msg.text && !post && !video ? (
      <View style={styles.responseActions} testID={`chat-response-actions-${msg.id}`}>
        <Pressable
          onPress={() => onCopy?.(msg)}
          style={styles.responseAction}
          accessibilityRole="button"
          accessibilityLabel={t("复制回复")}
          testID={`chat-copy-${msg.id}`}
        >
          <Ionicons name="copy-outline" size={17} color={colors.onSurfaceTertiary} />
        </Pressable>
        <FrostedPressable
          onPress={() => onFeedback?.(msg, "like")}
          disabled={feedbackSaving}
          style={[styles.responseAction, msg.feedback_rating === "like" && styles.responseActionSelected]}
          accessibilityRole="button"
          accessibilityLabel={t("喜欢这条回复")}
          accessibilityState={{ selected: msg.feedback_rating === "like", disabled: feedbackSaving }}
          aria-pressed={msg.feedback_rating === "like"}
          testID={`chat-like-${msg.id}`}
        >
          <Ionicons name={msg.feedback_rating === "like" ? "thumbs-up" : "thumbs-up-outline"} size={18} color={msg.feedback_rating === "like" ? colors.brand : colors.onSurfaceTertiary} />
        </FrostedPressable>
        <FrostedPressable
          onPress={() => onFeedback?.(msg, "dislike")}
          disabled={feedbackSaving}
          style={[styles.responseAction, msg.feedback_rating === "dislike" && styles.responseActionSelected]}
          accessibilityRole="button"
          accessibilityLabel={t("不喜欢这条回复")}
          accessibilityState={{ selected: msg.feedback_rating === "dislike", disabled: feedbackSaving }}
          aria-pressed={msg.feedback_rating === "dislike"}
          testID={`chat-dislike-${msg.id}`}
        >
          <Ionicons name={msg.feedback_rating === "dislike" ? "thumbs-down" : "thumbs-down-outline"} size={18} color={msg.feedback_rating === "dislike" ? colors.brand : colors.onSurfaceTertiary} />
        </FrostedPressable>
        <FrostedPressable
          onPress={() => onReport?.(msg)}
          disabled={msg.reported === true}
          style={[styles.responseAction, msg.reported === true && styles.responseActionSelected]}
          accessibilityRole="button"
          accessibilityLabel={msg.reported ? t("已举报这条回复") : t("举报这条回复")}
          accessibilityState={{ disabled: msg.reported === true }}
          testID={`chat-report-${msg.id}`}
        >
          <Ionicons name={msg.reported ? "flag" : "flag-outline"} size={17} color={msg.reported ? colors.brand : colors.onSurfaceTertiary} />
        </FrostedPressable>
      </View>
    ) : null}
  </>;

  const bubble = (!hasMedia || (media?.text ?? msg.text).trim()) ? <FinalChatBubble incoming={isAI} style={{maxWidth:alphaLayout?"100%":isAI?"88%":"92%",flexShrink:1,alignSelf:hasMedia?(isAI?"flex-start":"flex-end"):undefined,paddingHorizontal:16,paddingVertical:isAI?14:12}} testID={`bubble-${msg.role}`}>
    {hasMedia ? null : alphaLayout && msg.images_base64?.length ? <View style={styles.bubblePhotoBatch}>
      {msg.images_base64.map((uri, index) => <Image key={index} source={{uri}} style={styles.bubbleBatchPhoto} contentFit="cover" />)}
    </View> : msg.image_base64 ? (
      <Image
        source={{ uri: msg.image_base64 }}
        style={styles.bubbleImage}
        contentFit="cover"
      />
    ) : null}
    {(media?.text ?? msg.text) && (hasMedia || !post && !video) ? (
      <FinalText style={[styles.bubbleText, {color:palette.ink,fontSize:16,lineHeight:24,fontWeight:"400"}]}>
        {isAI ? (
          <RichText text={media?.text ?? msg.text} />
        ) : (
          msg.text
        )}
      </FinalText>
    ) : null}
    {post && !hasMedia ? (
      <Pressable
        style={styles.postCard}
        onPress={() => { if (capture() !== null) router.push({ pathname: "/daily-post", params: { id: post.id } }); }}
        accessibilityRole="button"
        testID="chat-daily-post-card"
      >
        <NuriText secondary style={styles.postCardEyebrow}>{t("每日精选")}</NuriText>
        <NuriText style={styles.postCardTitle}>{postHeadline || t("打开推荐的家长分享")}</NuriText>
        {postPreview ? <NuriText style={styles.postCardSummary} numberOfLines={3} testID="chat-daily-post-summary">{postPreview}</NuriText> : null}
        <View style={styles.postCardCta}>
          <NuriText style={styles.postCardCtaText}>{t("查看摘要与来源")}</NuriText>
          <NuriIcon name="arrowRight" />
        </View>
      </Pressable>
    ) : null}
    {video && !hasMedia ? <Pressable style={styles.postCard}
      onPress={() => { if (capture() !== null) router.push({ pathname: "/daily-video", params: { id: video.id } }); }}
      accessibilityRole="button" testID="chat-daily-video-card">
      <NuriText secondary style={styles.postCardEyebrow} testID="chat-daily-video-source">YouTube · {t("精选视频")}</NuriText>
      <NuriText style={styles.postCardTitle}>{t("在YouTube查看推荐视频")}</NuriText>
      {videoPreview ? <NuriText style={styles.postCardSummary} numberOfLines={3} testID="chat-daily-video-summary">{videoPreview}</NuriText> : null}
      <NuriText secondary style={styles.postCardEyebrow}>{t("AI 检索摘要 · 非完整视频摘要")}</NuriText>
      <View style={styles.postCardCta}><NuriText style={styles.postCardCtaText}>{t("查看摘要与来源")}</NuriText><NuriIcon name="arrowRight" /></View>
    </Pressable> : null}
    {!hasMedia ? responseActions : null}
      </FinalChatBubble> : null;

  return (
    <View
      style={[
        styles.row,
        alphaLayout && styles.messageAvatarGutter,
        { justifyContent: isAI ? "flex-start" : "flex-end" },
      ]}
    >
      {isAI?<Pressable onPress={()=>setActionsVisible(v=>!v)} accessibilityRole="button" accessibilityLabel={t("回复操作")} style={[styles.messageAvatar,alphaLayout&&styles.messageAvatarPosition]} hitSlop={4}><SceneAvatar size={36}/></Pressable>:null}
      {hasMedia && media ? <View style={styles.mediaMessageColumn}>
        {bubble}
        <ChatMediaCarousel items={media.items} comparison={media.comparison} onOpen={onOpenMedia} />
        {responseActions}
      </View> : bubble}
    </View>
  );
}

function PendingReply() {
  const { locale } = useT();
  return <View style={styles.pendingReply} testID="chat-typing">
    <View style={[styles.messageAvatar, styles.messageAvatarPosition]} accessibilityElementsHidden importantForAccessibility="no-hide-descendants"><SceneAvatar size={36} /></View>
    <FinalChatBubble incoming style={styles.pendingReplyBubble}>
      <FinalText accessibilityLiveRegion="polite" secondary size={14}>{locale==="en"?"Nuri is thinking…":"Nuri正在思考中…"}</FinalText>
    </FinalChatBubble>
  </View>;
}

// ── Sub-component: animated "typing…" indicator ─────────────────────────────
function TypingDots() {
  const palette=useNuriTheme();
  const {locale}=useT();
  const dot1 = useRef(new Animated.Value(0)).current;
  const dot2 = useRef(new Animated.Value(0)).current;
  const dot3 = useRef(new Animated.Value(0)).current;

  useEffect(() => {
    const bounce = (dot: Animated.Value, delay: number) =>
      Animated.loop(
        Animated.sequence([
          Animated.delay(delay),
          Animated.timing(dot, {
            toValue: -5,
            duration: 280,
            easing: Easing.out(Easing.quad),
            useNativeDriver: true,
          }),
          Animated.timing(dot, {
            toValue: 0,
            duration: 280,
            easing: Easing.in(Easing.quad),
            useNativeDriver: true,
          }),
          Animated.delay(Math.max(0, 400 - delay)),
        ])
      );

    const a1 = bounce(dot1, 0);
    const a2 = bounce(dot2, 130);
    const a3 = bounce(dot3, 260);
    a1.start();
    a2.start();
    a3.start();
    return () => {
      a1.stop();
      a2.stop();
      a3.stop();
    };
  }, [dot1, dot2, dot3]);

  return (
    <GlassSurface kind="message" contentStyle={{padding:16,gap:8}} style={{width:"100%"}} testID="chat-typing">
      <View style={{flexDirection:"row",alignItems:"center",gap:8}}>
        <View style={{width:24,height:24}}><View style={{transform:[{scale:24/34}],transformOrigin:"top left"}}><SceneAvatar /></View></View>
        <NuriText style={{fontSize:15,lineHeight:22,fontWeight:"600"}}>Nuri</NuriText>
      </View>
      <NuriText accessibilityLiveRegion="polite" style={{fontSize:17,lineHeight:26}}>{locale==="en"?"Nuri is replying…":translate(locale, "Nuri 正在回复…")}</NuriText>
        <View style={{flexDirection:"row",gap:5,alignItems:"center",height:16}}>
          {[dot1, dot2, dot3].map((dot, i) => (
            <Animated.View
              key={i}
              style={{width:7,height:7,borderRadius:3.5,backgroundColor:palette.ink,opacity:.85,transform:[{translateY:dot}]}}
            />
          ))}
        </View>
    </GlassSurface>
  );
}

// ── Styles ───────────────────────────────────────────────────────────────────
const styles = StyleSheet.create({
  safe: { flex: 1, backgroundColor: "transparent" },
  phoneCanvas: { flex: 1, alignSelf: "center", overflow: "hidden" },
  backgroundImage: { ...StyleSheet.absoluteFillObject, width: "100%", height: "100%" },
  haloBlue: { position: "absolute", width: 396, height: 396, borderRadius: 198, backgroundColor: "rgba(123,166,255,0.82)", left: -188, top: 142 },
  haloRed: { position: "absolute", width: 384, height: 384, borderRadius: 192, backgroundColor: "rgba(255,118,139,0.74)", right: -204, bottom: -58 },

  header: {
    flexDirection: "row", alignItems: "center", paddingHorizontal: 16, paddingTop: 12, paddingBottom: 14, gap: 4,
  },
  backBtn: {
    width: 28, height: 36,
    alignItems: "center",
    justifyContent: "center",
  },
  headerName: {
    fontSize: 24, fontWeight: "900", color: "#3A2F5A",
  },
  onlineRow: {
    flexDirection: "row",
    alignItems: "center",
    gap: 4,
    marginTop: 1,
  },
  onlineDot: {
    width: 6,
    height: 6,
    borderRadius: 3,
    backgroundColor: colors.success,
  },
  headerSub: { fontSize: type.sm, color: colors.muted },

  scroll: { paddingHorizontal: 18, paddingVertical: 16, paddingBottom: 18, gap: 12 },
  historyStatus: {
    alignSelf: "center",
    alignItems: "center",
    flexDirection: "row",
    gap: spacing.sm,
    marginVertical: spacing.lg,
    paddingHorizontal: spacing.lg,
    paddingVertical: spacing.md,
    borderRadius: radius.lg,
    backgroundColor: "rgba(255,255,255,0.86)",
  },
  historyStatusText: { color: colors.onSurface, fontSize: type.sm, fontWeight: "600" },
  row: { flexDirection: "row", width:"100%", minWidth:0, maxWidth:"100%", marginBottom: spacing.sm, alignItems: "flex-end" },
  // Both roles reserve the same gutter, including when the user has no avatar.
  messageAvatarGutter: { paddingLeft: 44 },
  mediaMessageColumn: { width: "100%", flexShrink: 1, minWidth: 0, alignItems: "flex-start" },
  messageAvatar: { width: 36, minHeight: 44, alignSelf: "flex-end", justifyContent: "center", marginRight: 8 },
  // Keep the avatar on the first line while tokens grow the reply below it.
  // A bottom anchor moves once for text layout and again for scroll placement.
  messageAvatarPosition: { position: "absolute", left: 0, top: 8 },
  alphaVoiceDock: { marginLeft: 3, marginRight: 5 },
  pendingReply: { flexDirection: "row", alignItems: "flex-start", alignSelf: "flex-start", paddingLeft: 44, width: "100%", minWidth: 0, marginBottom: spacing.sm, maxWidth: "100%" },
  pendingReplyBubble: { minHeight: 52, justifyContent: "center", paddingHorizontal: 16, paddingVertical: 14 },
  avatarSlot: { width: 38, marginRight: 6, alignItems: "center" },

  bubble: {
    maxWidth: "88%", paddingVertical: 14, paddingHorizontal: 18, borderRadius: 25,
  },
  bubbleAI: {
    backgroundColor: "#fff",
    borderTopLeftRadius: 25,
    shadowColor: "#000",
    shadowOffset: { width: 0, height: 1 },
    shadowOpacity: 0.06,
    shadowRadius: 4,
    elevation: 2,
  },
  bubbleUser: {
    borderTopRightRadius: 25,
    backgroundColor: "#5D86E8",
  },
  senderLabel: { display: "none" },
  bubbleText: { color: "#241C3F", fontSize: 16, lineHeight: 21 },
  bubbleImage: {
    width: 160,
    height: 120,
    borderRadius: radius.sm,
    marginBottom: spacing.sm,
    backgroundColor: colors.surfaceTertiary,
  },
  bubblePhotoBatch: {
    flexDirection: "row",
    flexWrap: "wrap",
    gap: 6,
    width: 192,
    maxWidth: "100%",
    marginBottom: 8,
  },
  bubbleBatchPhoto: {
    width: 60,
    height: 60,
    borderRadius: 8,
    backgroundColor: colors.surfaceTertiary,
  },
  responseActions: {
    flexDirection: "row",
    alignItems: "center",
    // Keep the 17/18pt native icons inside separate, non-overlapping 44pt targets.
    width: 132,
    height: 44,
    gap: 0,
    marginTop: 10,
  },
  responseAction: {
    width: 44,
    height: 44,
    borderRadius: 22,
    alignItems: "center",
    justifyContent: "center",
  },
  responseActionSelected: { backgroundColor: "rgba(108, 79, 214, 0.12)" },

  bold: { fontWeight: "700" },
  typingBubble: { paddingVertical: spacing.md },
  dotsRow: { flexDirection: "row", gap: 5, alignItems: "center", height: 16 },
  dot: {
    width: 7,
    height: 7,
    borderRadius: 3.5,
    backgroundColor: colors.brand,
    opacity: 0.85,
  },

  cardDivider: {
    flexDirection: "row",
    alignItems: "center",
    gap: spacing.sm,
    marginVertical: spacing.md,
    paddingHorizontal: spacing.sm,
  },
  cardDividerLine: { flex: 1, height: 1, backgroundColor: colors.border },
  postCard: {
    minHeight: 44,
    gap: 8,
  },
  postCardEyebrow: { fontSize: 12, lineHeight:16 },
  postCardTitle: { fontSize: 17, lineHeight: 22, fontWeight: "500" },
  postCardSummary: {fontSize:17,lineHeight:26},
  postCardLine: { fontSize: type.sm, lineHeight: 19, color: colors.onSurfaceTertiary },
  postCardCta: { flexDirection: "row", alignItems: "center", gap: 4, marginTop: 2 },
  postCardCtaText: { fontSize: 15, lineHeight:22, fontWeight: "500" },
  videoThumbWrap: { borderRadius: 12, overflow: "hidden", aspectRatio: 16 / 9, backgroundColor: "#000000", marginBottom: 4 },
  videoThumb: { width: "100%", height: "100%" },
  cardDividerLabel: {
    flexDirection: "row",
    alignItems: "center",
    gap: 5,
    maxWidth: "62%",
  },
  cardDividerText: {
    fontSize: type.sm,
    color: colors.onSurfaceTertiary,
    fontWeight: "600",
    flexShrink: 1,
  },
  memoryContextCard: {
    marginBottom: spacing.sm,
    padding: spacing.md,
    borderRadius: radius.lg,
    borderWidth: 1,
    borderColor: "rgba(100, 76, 195, 0.24)",
    backgroundColor: "rgba(250, 248, 255, 0.94)",
    gap: spacing.sm,
    shadowColor: colors.brand,
    shadowOffset: { width: 0, height: 2 },
    shadowOpacity: 0.08,
    shadowRadius: 8,
    elevation: 2,
  },
  memoryContextHeader: {
    flexDirection: "row",
    alignItems: "center",
    gap: spacing.sm,
  },
  memoryContextIcon: {
    width: 32,
    height: 32,
    borderRadius: 16,
    alignItems: "center",
    justifyContent: "center",
    backgroundColor: "#EEE9FF",
  },
  memoryContextTitle: {
    flex: 1,
    color: "#3A2F5A",
    fontSize: type.base,
    fontWeight: "800",
  },
  memoryContextNotice: {
    color: colors.onSurfaceTertiary,
    fontSize: type.sm,
    lineHeight: 19,
  },
  memoryContextItems: {
    gap: spacing.sm,
    paddingTop: 2,
  },
  memoryContextItem: {
    flexDirection: "row",
    alignItems: "flex-start",
    gap: spacing.sm,
    paddingVertical: 8,
  },
  memoryContextBullet: {
    width: 6,
    height: 6,
    borderRadius: 3,
    marginTop: 7,
    backgroundColor: colors.brand,
  },
  memoryContextText: {
    flex: 1,
    color: colors.onSurface,
    fontSize: type.sm,
    lineHeight: 20,
  },
  transitionTop: { flexDirection: "row", alignItems: "center", gap: spacing.sm },
  transitionTitle: { fontSize: type.lg, fontWeight: "700", color: colors.onSurface },
  transitionSub: {
    fontSize: type.sm,
    color: colors.muted,
    marginTop: spacing.sm,
    lineHeight: 18,
  },
  transitionBtn: {
    marginTop: spacing.md,
    backgroundColor: colors.brand,
    paddingVertical: spacing.sm + 2,
    borderRadius: radius.md,
    flexDirection: "row",
    justifyContent: "center",
    alignItems: "center",
    gap: spacing.sm,
  },
  transitionBtnText: { color: "#fff", fontWeight: "700", fontSize: type.base },

  planCard: {
    flex: 1,
    backgroundColor: "#fff",
    borderColor: colors.brand,
    borderWidth: 1,
    borderRadius: radius.md,
    padding: spacing.md,
    gap: 6,
  },
  planHead: { flexDirection: "row", alignItems: "center", gap: 5 },
  planBadge: { fontSize: 11, fontWeight: "700", color: colors.brand },
  planTitle: { fontSize: 15, fontWeight: "800", color: colors.onSurface },
  planGoal: { fontSize: 12, color: colors.muted },
  planTask: { gap: 2, marginTop: 4 },
  planAction: { fontSize: 13, color: colors.onSurface, lineHeight: 19 },
  planMeta: { fontSize: 12, color: colors.muted, lineHeight: 18 },
  planFoot: { fontSize: 11, color: colors.muted, marginTop: 4 },
  hospitalCard: {
    flex: 1,
    backgroundColor: "#fff",
    borderColor: colors.error,
    borderWidth: 1,
    borderRadius: radius.md,
    padding: spacing.md,
    gap: spacing.sm,
  },
  hospitalText: { fontSize: type.base, color: colors.onSurface, lineHeight: 20 },
  hospitalDivider: {
    height: 1,
    backgroundColor: colors.divider,
    marginVertical: spacing.xs,
  },
  hospitalRow: {
    flexDirection: "row",
    gap: spacing.sm,
    alignItems: "center",
    paddingVertical: 4,
  },
  hospitalName: { fontSize: type.base, fontWeight: "600", color: colors.onSurface },
  hospitalMeta: { fontSize: type.sm, color: colors.muted, marginTop: 2 },

  composer: {
    paddingHorizontal: spacing.md,
    paddingTop: spacing.sm,
    paddingBottom: spacing.md,
    gap: spacing.sm,
  },
  imageProcessing: {
    alignSelf: "flex-start",
    flexDirection: "row",
    alignItems: "center",
    gap: spacing.sm,
    paddingHorizontal: spacing.md,
    paddingVertical: spacing.sm,
    borderRadius: radius.lg,
    backgroundColor: "rgba(255,255,255,0.94)",
  },
  imageProcessingText: {
    color: colors.onSurfaceTertiary,
    fontSize: type.sm,
    fontWeight: "600",
  },
  imagePreview: {
    flexDirection: "row",
    alignItems: "center",
    gap: spacing.sm,
    padding: spacing.sm,
    paddingRight: spacing.md,
    borderRadius: radius.lg,
    borderWidth: 1,
    borderColor: "rgba(100,76,195,0.22)",
    backgroundColor: "rgba(255,255,255,0.96)",
    shadowColor: "#3A2F5A",
    shadowOffset: { width: 0, height: 2 },
    shadowOpacity: 0.08,
    shadowRadius: 8,
    elevation: 2,
  },
  imagePreviewThumb: {
    width: 64,
    height: 64,
    borderRadius: radius.md,
    backgroundColor: colors.surfaceTertiary,
  },
  imagePreviewCopy: { flex: 1, gap: 3 },
  imagePreviewTitle: { color: colors.onSurface, fontSize: type.sm, fontWeight: "800" },
  imagePreviewHint: { color: colors.muted, fontSize: 11, lineHeight: 16 },
  imageRemove: {
    width: 32,
    height: 32,
    borderRadius: 16,
    alignItems: "center",
    justifyContent: "center",
    backgroundColor: "#F0ECFA",
  },
  inputPill: {
    flexDirection: "row",
    alignItems: "center",
    backgroundColor: "#fff",
    borderRadius: 24,
    borderWidth: 1,
    borderColor: "#3A2F5A",
    paddingLeft: 6,
    paddingRight: 6,
    gap: spacing.sm,
  },
  iconBtn: {
    width: 38,
    height: 38,
    borderRadius: radius.pill,
    backgroundColor: "transparent",
    alignItems: "center",
    justifyContent: "center",
  },
  input: {
    flex: 1,
    minHeight: 38,
    maxHeight: 110,
    paddingVertical: Platform.OS === "ios" ? 10 : 6,
    fontSize: type.base,
    color: colors.onSurface,
  },
  micBtn: {
    width: 38,
    height: 38,
    borderRadius: radius.pill,
    backgroundColor: "transparent",
    alignItems: "center",
    justifyContent: "center",
  },
  sendBtn: { backgroundColor: colors.brand },
  recordingBtn: { backgroundColor: "#E5484D" },
  voiceBanner: {
    flexDirection: "row",
    alignItems: "center",
    gap: 10,
    marginBottom: 8,
    paddingVertical: 8,
    paddingLeft: 14,
    paddingRight: 6,
    borderRadius: radius.lg,
    backgroundColor: "rgba(255,255,255,0.94)",
  },
  voiceDot: { width: 10, height: 10, borderRadius: 5, backgroundColor: "#E5484D" },
  voiceBannerText: { flex: 1, fontSize: type.sm, color: "#3A2F5A" },
  voiceBannerHint: { fontSize: type.sm, color: colors.muted },
  imageMenuOverlay: {
    flex: 1,
    alignItems: "center",
    justifyContent: "flex-end",
    paddingBottom: Platform.OS === "ios" ? 24 : 16,
    backgroundColor: "rgba(25,18,48,0.34)",
  },
  imageMenu: {
    padding: spacing.md,
    paddingTop: spacing.sm,
    borderRadius: 24,
    backgroundColor: "#FFFDFC",
    shadowColor: "#000",
    shadowOffset: { width: 0, height: 8 },
    shadowOpacity: 0.18,
    shadowRadius: 24,
    elevation: 12,
  },
  imageMenuHandle: {
    alignSelf: "center",
    width: 42,
    height: 4,
    borderRadius: 2,
    marginBottom: spacing.md,
    backgroundColor: "#D7D0E5",
  },
  imageMenuTitle: { color: colors.onSurface, fontSize: type.lg, fontWeight: "900" },
  imageMenuHint: {
    color: colors.muted,
    fontSize: type.sm,
    lineHeight: 19,
    marginTop: 4,
    marginBottom: spacing.sm,
  },
  imagePrivacyHint: {
    color: colors.onSurfaceTertiary,
    fontSize: 11,
    lineHeight: 16,
    marginBottom: spacing.sm,
    padding: spacing.sm,
    borderRadius: radius.md,
    backgroundColor: "#F5F1FD",
  },
  imageMenuAction: {
    flexDirection: "row",
    alignItems: "center",
    gap: spacing.md,
    minHeight: 58,
    borderBottomWidth: 1,
    borderBottomColor: colors.divider,
  },
  imageMenuIcon: {
    width: 38,
    height: 38,
    borderRadius: 19,
    alignItems: "center",
    justifyContent: "center",
    backgroundColor: "#F0ECFA",
  },
  imageMenuActionText: {
    flex: 1,
    color: colors.onSurface,
    fontSize: type.base,
    fontWeight: "700",
  },
  imageMenuCancel: {
    alignItems: "center",
    justifyContent: "center",
    minHeight: 48,
    marginTop: spacing.sm,
    borderRadius: radius.md,
    backgroundColor: "#F3F0F7",
  },
  imageMenuCancelText: { color: colors.onSurface, fontSize: type.base, fontWeight: "700" },
});
