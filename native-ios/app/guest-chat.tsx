import { useEffect, useRef, useState } from "react";
import { ActivityIndicator, Platform, Pressable, ScrollView, StyleSheet, TextInput, View, useWindowDimensions } from "react-native";
import { Redirect, useRouter } from "expo-router";
import { useT } from "@/src/i18n";
import { NuriText } from "@/src/uiux48/Primitives";
import { clearGuestChat, emptyGuestChat, guestLocale, guestPayload, guestStrings, guestWebEnabled, MAX_GUEST_QUESTION, readGuestChat, saveGuestChat } from "@/src/guestChat";

export default function GuestChatRoute() {
  if (Platform.OS !== "web" || !guestWebEnabled) return <Redirect href="/welcome" />;
  return <GuestChat />;
}

function GuestChat() {
  const router = useRouter();
  const { locale } = useT();
  const language = guestLocale(locale);
  const t = guestStrings[language];
  const { width } = useWindowDimensions();
  const wide = width >= 720;
  const [chat, setChat] = useState(emptyGuestChat);
  const [ready, setReady] = useState(false);
  const [draft, setDraft] = useState("");
  const [ageDraft, setAgeDraft] = useState("");
  const [editingAge, setEditingAge] = useState(true);
  const [pending, setPending] = useState("");
  const [notice, setNotice] = useState<"ageError" | "quota" | "tooLong" | "unavailable" | null>(null);
  const [confirmClear, setConfirmClear] = useState(false);
  const scroll = useRef<ScrollView>(null);
  const inFlight = useRef<AbortController | null>(null);

  useEffect(() => {
    const restored = readGuestChat();
    setChat(restored);
    setAgeDraft(restored.age?.toString() ?? "");
    setEditingAge(restored.messages.length === 0);
    setReady(true);
    return () => { inFlight.current?.abort(); inFlight.current = null; };
  }, []);

  function changeAge() {
    if (inFlight.current) return;
    const age = ageDraft.trim();
    if (age && (!/^\d{1,3}$/.test(age) || Number(age) > 216)) { setNotice("ageError"); return; }
    setChat(saveGuestChat({ ...chat, age: age ? Number(age) : null }));
    setEditingAge(false);
    if (notice === "ageError") setNotice(null);
  }

  function clear() {
    inFlight.current?.abort();
    inFlight.current = null;
    setChat(clearGuestChat());
    setAgeDraft("");
    setDraft("");
    setEditingAge(true);
    setNotice(null);
    setPending("");
    setConfirmClear(false);
  }

  async function send() {
    const text = draft.trim();
    if (!text || !chat.consent || inFlight.current || notice === "quota") return;
    const age = ageDraft.trim();
    if (editingAge && age && (!/^\d{1,3}$/.test(age) || Number(age) > 216)) { setNotice("ageError"); return; }
    const snapshot = editingAge ? { ...chat, age: age ? Number(age) : null } : chat;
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
      setChat(saveGuestChat({ ...snapshot, messages: [...snapshot.messages, { role: "user", text }, { role: "assistant", text: data.reply }] }));
      setEditingAge(false);
    } catch {
      if (!controller.signal.aborted) { setNotice("unavailable"); setDraft(text); }
    } finally {
      if (inFlight.current === controller) { inFlight.current = null; setPending(""); }
    }
  }

  return <View style={styles.screen} testID="guest-chat">
    <View style={[styles.header, wide ? styles.wide : null]}>
      <NuriText accessibilityRole="header" style={styles.heading}>{t.title}</NuriText>
      <View style={styles.actions}>
        <Action label={t.login} onPress={() => router.push("/login")} id="guest-login" />
        <Action label={t.register} onPress={() => router.push("/register")} id="guest-register" />
      </View>
    </View>
    <View style={[styles.main, wide ? styles.wide : null]}>
      <ScrollView ref={scroll} keyboardShouldPersistTaps="handled" contentContainerStyle={styles.history}
        onContentSizeChange={() => scroll.current?.scrollToEnd({ animated: false })}>
        <Bubble text={t.opening} />
        {chat.messages.map((message, index) => <Bubble key={index} text={message.text} mine={message.role === "user"} />)}
        {pending ? <><Bubble text={pending} mine /><NuriText secondary accessibilityLiveRegion="polite">{t.waiting}</NuriText></> : null}
      </ScrollView>
      {!ready ? <ActivityIndicator /> : !chat.consent ? <View style={styles.footer}>
        <NuriText secondary>{t.disclosure}</NuriText>
        <Action primary label={t.consent} onPress={() => setChat(saveGuestChat({ ...chat, consent: true }))} id="guest-consent" />
      </View> : <View style={styles.footer}>
        {confirmClear ? <View style={styles.actions}>
          <NuriText>{t.confirm}</NuriText><Action label={t.cancel} onPress={() => setConfirmClear(false)} />
          <Action label={t.remove} onPress={clear} id="guest-clear-confirm" />
        </View> : <View style={styles.actions}>
          {editingAge ? <>
            <TextInput style={[styles.field, styles.age]} placeholder={t.age} accessibilityLabel={t.age} keyboardType="number-pad"
              value={ageDraft} onChangeText={setAgeDraft} maxLength={3} editable={!pending} testID="guest-age" />
            <Action label={t.apply} onPress={changeAge} />
          </> : <Action label={t.editAge} onPress={() => setEditingAge(true)} />}
          <Action label={t.remove} onPress={() => setConfirmClear(true)} id="guest-clear" />
        </View>}
        {notice ? <NuriText accessibilityRole="alert" accessibilityLiveRegion="polite" testID="guest-notice">{t[notice]}</NuriText> : null}
        <View style={styles.composer}>
          <TextInput style={[styles.field, styles.draft]} placeholder={t.placeholder} accessibilityLabel={t.placeholder}
            value={draft} onChangeText={setDraft} maxLength={MAX_GUEST_QUESTION} editable={!pending && notice !== "quota"}
            onSubmitEditing={() => void send()} returnKeyType="send" testID="guest-draft" />
          <Action label={t.send} primary onPress={() => void send()} disabled={!draft.trim() || Boolean(pending) || notice === "quota"} id="guest-send" />
        </View>
      </View>}
    </View>
  </View>;
}

function Action({ label, onPress, primary = false, disabled = false, id }: {
  label: string; onPress: () => void; primary?: boolean; disabled?: boolean; id?: string;
}) {
  return <Pressable accessibilityRole="button" accessibilityState={{ disabled }} disabled={disabled} onPress={onPress} testID={id}
    style={({ pressed }) => [styles.action, primary && styles.primary, (pressed || disabled) && styles.dim]}>
    <NuriText style={primary ? styles.primaryText : styles.actionText}>{label}</NuriText>
  </Pressable>;
}

function Bubble({ text, mine = false }: { text: string; mine?: boolean }) {
  return <View style={[styles.bubble, mine ? styles.mine : styles.theirs]}><NuriText style={styles.message}>{text}</NuriText></View>;
}

const styles = StyleSheet.create({
  screen: { flex: 1, minHeight: 0, paddingHorizontal: 14 },
  header: { width: "100%", maxWidth: 1000, alignSelf: "center", flexDirection: "row", alignItems: "center", justifyContent: "space-between", flexWrap: "wrap", gap: 8, paddingTop: 10 },
  heading: { fontSize: 20, fontWeight: "600", color: "#3d3542" },
  main: { width: "100%", maxWidth: 1000, alignSelf: "center", flex: 1, minHeight: 0 },
  wide: { paddingHorizontal: 34 },
  history: { gap: 14, paddingVertical: 18 },
  bubble: { maxWidth: "84%", borderRadius: 18, paddingVertical: 12, paddingHorizontal: 16 },
  theirs: { backgroundColor: "#fffaf3", alignSelf: "flex-start" },
  mine: { backgroundColor: "#f6e0dc", alignSelf: "flex-end" },
  message: { fontSize: 16, lineHeight: 24, color: "#3d3542" },
  actions: { flexDirection: "row", alignItems: "center", flexWrap: "wrap", gap: 6 },
  action: { minHeight: 44, justifyContent: "center", alignItems: "center", alignSelf: "flex-start", paddingHorizontal: 13, borderRadius: 22 },
  actionText: { color: "#6b4b69", fontSize: 14 },
  primary: { backgroundColor: "#ad4052" },
  primaryText: { color: "#fffaf8", fontWeight: "600", fontSize: 14 },
  dim: { opacity: 0.58 },
  field: { fontSize: 16, minHeight: 44, paddingHorizontal: 14, borderRadius: 22, backgroundColor: "#fffaf3", color: "#3d3542" },
  age: { width: 196, maxWidth: "100%" },
  draft: { flex: 1, minWidth: 0 },
  composer: { flexDirection: "row", alignItems: "flex-start", gap: 8 },
  footer: { paddingTop: 8, paddingBottom: 14, gap: 6 },
});
