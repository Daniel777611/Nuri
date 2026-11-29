import { useCallback, useEffect, useRef, useState } from "react";
import { Keyboard, Modal, Platform, Pressable, ScrollView, StyleSheet, View, useWindowDimensions } from "react-native";
import { Redirect, useLocalSearchParams, useRouter } from "expo-router";
import { MessageBubble, TypingDots, copyChatText } from "@/app/chat/[id]";
import ConfirmDialog from "@/src/components/ConfirmDialog";
import Toast from "@/src/components/Toast";
import { useT } from "@/src/i18n";
import type { ChatAttachmentAnchor } from "@/src/chatAttachments";
import { clearGuestChat, emptyGuestChat, guestAgeFromAnswer, guestLocale, guestPayload, guestStrings, guestWebEnabled, MAX_GUEST_QUESTION, readGuestChat, saveGuestChat, type GuestChatState, type GuestMessage } from "@/src/guestChat";
import { guestDiscovery } from "@/src/guestDiscovery";
import { ChatAttachmentMenu } from "@/src/uiux48/ChatAttachmentMenu";
import { ChatThreadLayout } from "@/src/uiux48/ChatThreadLayout";
import { NuriComposer } from "@/src/uiux48/Composer";
import { NuriText } from "@/src/uiux48/Primitives";
import { useComposerDockInset } from "@/src/uiux48/useComposerDock";
import { FinalSurface, FinalText } from "@/src/uiuxfinal/Primitives";
import { SettingsButton } from "@/src/uiuxfinal/Settings";

type Prompt = "consent" | "limited" | "options" | "clear";

export default function GuestChatRoute() {
  if (Platform.OS !== "web" || !guestWebEnabled) return <Redirect href="/welcome" />;
  return <GuestChat />;
}

function GuestChat() {
  const router = useRouter();
  const { topic } = useLocalSearchParams<{topic?: string}>();
  const { locale } = useT();
  const language = guestLocale(locale);
  const t = guestStrings[language];
  const dockBottom = useComposerDockInset();
  const { height } = useWindowDimensions();
  const [chat, setChat] = useState(emptyGuestChat);
  const [ready, setReady] = useState(false);
  const [draft, setDraft] = useState(() => topic === "reading" ? guestDiscovery[language].readingPrompt : topic === "tantrums" ? guestDiscovery[language].tantrumPrompt : "");
  const [pending, setPending] = useState("");
  const [notice, setNotice] = useState<"quota" | "tooLong" | "unavailable" | null>(null);
  const [prompt, setPrompt] = useState<Prompt | null>(null);
  const [menu, setMenu] = useState<ChatAttachmentAnchor | null>(null);
  const [toast, setToast] = useState("");
  const toastTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const [composerSpace, setComposerSpace] = useState<number>();
  const scroll = useRef<ScrollView>(null);
  const inFlight = useRef<AbortController | null>(null);
  const replyKeys = useRef(new WeakMap<GuestMessage, string>());
  const replyNumber = useRef(0);
  const scrollToLatest = useCallback(() => scroll.current?.scrollToEnd({ animated: false }), []);

  useEffect(() => {
    setChat(readGuestChat());
    setReady(true);
    return () => {
      inFlight.current?.abort();
      inFlight.current = null;
      if (toastTimer.current) clearTimeout(toastTimer.current);
    };
  }, []);

  function openPrompt(next: Prompt) {
    Keyboard.dismiss();
    setMenu(null);
    setPrompt(next);
  }

  function clear() {
    inFlight.current?.abort();
    inFlight.current = null;
    setChat(clearGuestChat());
    setDraft("");
    if (notice !== "quota") setNotice(null);
    setPending("");
    setPrompt(null);
  }

  async function submit(text: string, base: GuestChatState) {
    if (!text || !base.consent || inFlight.current || notice === "quota") return;
    const snapshot = { ...base, age: guestAgeFromAnswer(text) ?? base.age };
    const controller = new AbortController();
    inFlight.current = controller;
    setNotice(null);
    setPending(text);
    setDraft("");
    try {
      const result = await fetch("/api/guest/chat", {
        method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
        body: JSON.stringify(guestPayload(snapshot, language, text)), signal: controller.signal,
      });
      if (controller.signal.aborted) return;
      if (!result.ok) {
        setNotice(result.status === 429 ? "quota" : result.status === 413 ? "tooLong" : "unavailable");
        setDraft(text);
        return;
      }
      const data: { reply?: unknown } = await result.json();
      if (controller.signal.aborted) return;
      if (typeof data.reply !== "string" || !data.reply.trim()) throw new Error("Empty reply");
      const reply: GuestMessage = { role: "assistant", text: data.reply };
      replyKeys.current.set(reply, `guest-reply-${++replyNumber.current}`);
      setChat(saveGuestChat({ ...snapshot, messages: [...snapshot.messages, { role: "user", text }, reply] }));
    } catch {
      if (!controller.signal.aborted) { setNotice("unavailable"); setDraft(text); }
    } finally {
      if (inFlight.current === controller) { inFlight.current = null; setPending(""); }
    }
  }

  function send() {
    const text = draft.trim();
    if (!text || !ready || inFlight.current || notice === "quota") return;
    if (!chat.consent) { openPrompt("consent"); return; }
    void submit(text, chat);
  }

  function consentAndSend() {
    setPrompt(null);
    const snapshot = saveGuestChat({ ...chat, consent: true });
    setChat(snapshot);
    void submit(draft.trim(), snapshot);
  }

  function copy(text: string) {
    void copyChatText(text).then(() => {
      if (toastTimer.current) clearTimeout(toastTimer.current);
      setToast(t.copied);
      toastTimer.current = setTimeout(() => setToast(""), 1600);
    }).catch(() => {});
  }

  const limitFeature = () => openPrompt("limited");
  const goTo = (route: "/login" | "/register") => { setPrompt(null); router.push(route); };
  const bubble = (id: string, role: "ai" | "user", text: string, webRevealKey?: string) => <MessageBubble key={webRevealKey??id}
    msg={{ id, role, text, webRevealKey }} onCopy={message => copy(message.text)} onFeedback={limitFeature} onReport={limitFeature} />;

  return <ChatThreadLayout testID="guest-chat" scrollRef={scroll} dockBottom={dockBottom}
    onLayout={e => { const h = e.nativeEvent.layout.height; setComposerSpace(previous => previous === h ? previous : h); }}
    onScrollLayout={scrollToLatest} onContentSizeChange={scrollToLatest}
    composer={<>
      <NuriComposer value={draft} onChangeText={value => setDraft(value.slice(0, MAX_GUEST_QUESTION))}
        availableHeight={composerSpace} onSend={send} onAttach={anchor => setMenu(anchor ?? { x: 27, y: height - dockBottom - 60, width: 60, height: 60 })}
        onMic={limitFeature} busy={Boolean(pending)} disabled={!ready || notice === "quota"} />
      {notice ? <View style={styles.notice}>
        <NuriText accessibilityRole="alert" accessibilityLiveRegion="polite" testID="guest-notice">{t[notice]}</NuriText>
        {notice === "quota" ? <Pressable accessibilityRole="button" onPress={() => router.push("/login")} testID="guest-quota-login">
          <FinalText style={styles.loginLink}>{t.login}</FinalText>
        </Pressable> : null}
      </View> : null}
    </>}
    overlay={<>
      <Modal visible={menu !== null} transparent animationType="fade" onRequestClose={() => setMenu(null)}>
        <View style={styles.modal} testID="chat-attachment-overlay">
          <Pressable style={StyleSheet.absoluteFill} accessibilityRole="button" accessibilityLabel={t.cancel} onPress={() => setMenu(null)} />
          <ChatAttachmentMenu anchor={menu ?? undefined} onCamera={limitFeature} onLibrary={limitFeature} onDismiss={() => setMenu(null)} />
          {menu ? <FinalSurface style={{ position: "absolute", left: menu.x + menu.width + 8, top: Math.max(0, menu.y - 63) }} radius={20}>
            <Pressable style={styles.options} onPress={() => openPrompt("options")} accessibilityRole="button" testID="guest-chat-options">
              <FinalText size={14}>{t.options}</FinalText>
            </Pressable>
          </FinalSurface> : null}
        </View>
      </Modal>
      <Modal visible={prompt !== null} transparent animationType="fade" onRequestClose={() => setPrompt(null)}>
        {prompt === "consent" ? <ConfirmDialog visible title={t.consentTitle} message={t.disclosure}
          confirmText={t.consent} cancelText={t.cancel} onConfirm={consentAndSend} onCancel={() => setPrompt(null)} />
          : prompt === "clear" ? <ConfirmDialog visible title={t.remove} message={t.confirm} danger
            confirmText={t.remove} cancelText={t.cancel} onConfirm={clear} onCancel={() => setPrompt(null)} />
          : prompt ? <View style={styles.sheetBackdrop} accessibilityViewIsModal>
            <FinalSurface style={styles.sheet} contentStyle={styles.sheetContent}>
              <FinalText size={20}>{prompt === "limited" ? t.limitTitle : t.options}</FinalText>
              {prompt === "limited" ? <FinalText secondary>{t.limitDetail}</FinalText> : null}
              <SettingsButton label={t.login} onPress={() => goTo("/login")} testID="guest-login" />
              <SettingsButton label={t.register} secondary onPress={() => goTo("/register")} testID="guest-register" />
              {prompt === "options" && chat.consent ? <SettingsButton label={t.remove} secondary onPress={() => setPrompt("clear")} testID="guest-clear" /> : null}
              <SettingsButton label={t.cancel} secondary onPress={() => setPrompt(null)} />
            </FinalSurface>
          </View> : null}
      </Modal>
      <Toast message={toast} />
    </>}>
    {bubble("guest-opening", "ai", t.opening)}
    {chat.messages.map((message, index) => bubble(`guest-${index}`, message.role === "user" ? "user" : "ai", message.text, replyKeys.current.get(message)))}
    {pending ? <>
      <MessageBubble msg={{ id: "guest-pending", role: "user", text: pending }} actionsEnabled={false} />
      <TypingDots />
    </> : null}
  </ChatThreadLayout>;
}

const styles = StyleSheet.create({
  notice: { paddingTop: 8, gap: 8 },
  loginLink: { textDecorationLine: "underline", paddingVertical: 4 },
  options: { minHeight: 44, paddingHorizontal: 14, justifyContent: "center" },
  modal: { flex: 1 },
  sheetBackdrop: { flex: 1, justifyContent: "center", alignItems: "center", padding: 24, backgroundColor: "rgba(49,36,49,.14)" },
  sheet: { width: "100%", maxWidth: 440 },
  sheetContent: { gap: 12, padding: 24 },
});
