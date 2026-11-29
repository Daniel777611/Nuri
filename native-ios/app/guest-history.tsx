import { useCallback, useRef, useState } from "react";
import { Redirect, useFocusEffect, useRouter } from "expo-router";
import { ActivityIndicator, Platform, ScrollView, StyleSheet, View } from "react-native";
import { ApiError, apiRequest, auth } from "@/src/api";
import { useT } from "@/src/i18n";
import { guestLocale, guestWebEnabled, GUEST_CONSENT_VERSION, readGuestChat, type GuestMessage } from "@/src/guestChat";
import { guestHistoryCopy } from "@/src/guestHistoryCopy";
import { NuriButton, NuriText } from "@/src/uiux48/Primitives";
import { useAccountScope, useAccountState } from "@/src/useAccountState";

type Archive = { digest: string; created_at: string; messages: GuestMessage[] };
type ScreenState = "loading" | "ready" | "signedOut" | "failed";

export default function GuestHistoryRoute() {
  if (Platform.OS !== "web" || !guestWebEnabled) return <Redirect href="/" />;
  return <GuestHistory />;
}

function GuestHistory() {
  const router = useRouter();
  const { locale } = useT();
  const language = guestLocale(locale);
  const copy = guestHistoryCopy[language];
  const { capture, current } = useAccountScope();
  const [local, setLocal] = useState<GuestMessage[]>([]);
  const [archives, setArchives] = useAccountState<Archive[]>([]);
  const [status, setStatus] = useAccountState<ScreenState>("loading");
  const [busy, setBusy] = useAccountState(false);
  const [confirmDelete, setConfirmDelete] = useAccountState<string | null>(null);
  const [notice, setNotice] = useAccountState<"done" | "full" | "unavailable" | null>(null);
  const actionRef = useRef<number | null>(null);

  const load = useCallback(async () => {
    const ticket = capture();
    if (ticket === null) return;
    setStatus("loading");
    try {
      const token = await auth.getToken();
      if (!current(ticket)) return;
      if (!token) { setStatus("signedOut"); return; }
      const result = await apiRequest<{ archives: Archive[] }>("/guest/history");
      if (!current(ticket)) return;
      setArchives(result.archives);
      setLocal(readGuestChat().messages);
      setStatus("ready");
    } catch (error) {
      if (current(ticket)) setStatus(error instanceof ApiError && error.status === 401 ? "signedOut" : "failed");
    }
  }, [capture, current, setArchives, setStatus]);

  useFocusEffect(useCallback(() => { void load(); }, [load]));

  async function write(copyToAccount: boolean, digest?: string) {
    const ticket = capture();
    if (ticket === null || actionRef.current === ticket || status !== "ready") return;
    actionRef.current = ticket;
    setBusy(true);
    setNotice(null);
    try {
      if (copyToAccount) {
        const record = readGuestChat();
        if (!record.consent || !record.messages.length || JSON.stringify(record.messages) !== JSON.stringify(local)) {
          setLocal(record.messages);
          setNotice("unavailable");
          return;
        }
        await apiRequest("/guest/history", { method: "POST", body: JSON.stringify({ consent_version: GUEST_CONSENT_VERSION, messages: record.messages }) });
      } else {
        if (!digest || !/^[a-f0-9]{64}$/.test(digest)) return;
        await apiRequest(`/guest/history/${digest}`, { method: "DELETE" });
      }
      if (!current(ticket)) return;
      setConfirmDelete(null);
      if (copyToAccount) setNotice("done");
      await load();
    } catch (error) {
      if (current(ticket)) setNotice(error instanceof ApiError && error.status === 409 ? "full" : "unavailable");
    } finally {
      if (actionRef.current === ticket) actionRef.current = null;
      if (current(ticket)) setBusy(false);
    }
  }

  const renderTranscript = (messages: GuestMessage[]) => messages.map((message, index) => (
    <View key={index} style={[styles.message, message.role === "user" ? styles.user : null]}>
      <NuriText secondary style={styles.name}>{message.role === "user" ? copy.user : copy.nuri}</NuriText>
      <NuriText>{message.text}</NuriText>
    </View>
  ));

  return <ScrollView contentContainerStyle={styles.page} testID="guest-history">
    <NuriText accessibilityRole="header" style={styles.title}>{copy.title}</NuriText>
    <NuriButton label={copy.back} secondary onPress={() => router.replace("/")} />
    {status === "loading" ? <ActivityIndicator /> : status === "signedOut" ? <>
      <NuriText>{copy.signIn}</NuriText><NuriButton label={copy.login} onPress={() => router.push("/login")} />
    </> : status === "failed" ? <>
      <NuriText accessibilityRole="alert">{copy.unavailable}</NuriText>
      <NuriButton label={copy.retry} onPress={() => void load()} />
    </> : <>
      {local.length ? <View style={styles.section}>
        <NuriText accessibilityRole="header" style={styles.sectionTitle}>{copy.preview}</NuriText>
        <NuriText secondary>{copy.explain}</NuriText>
        {renderTranscript(local)}
        <NuriButton label={copy.confirm} disabled={busy} onPress={() => void write(true)} testID="guest-import-confirm" />
      </View> : null}
      {notice ? <NuriText accessibilityLiveRegion="polite" testID="guest-history-notice">{copy[notice]}</NuriText> : null}
      <NuriText accessibilityRole="header" style={styles.sectionTitle}>{copy.saved}</NuriText>
      {archives.length ? archives.map(archive => <View key={archive.digest} style={styles.section}>
        <NuriText secondary>{new Date(archive.created_at).toLocaleDateString(language)}</NuriText>
        {renderTranscript(archive.messages)}
        {confirmDelete === archive.digest ? <>
          <NuriText>{copy.deletePrompt}</NuriText>
          <NuriButton label={copy.remove} disabled={busy} onPress={() => void write(false, archive.digest)} testID="guest-delete-confirm" />
          <NuriButton label={copy.cancel} disabled={busy} secondary onPress={() => setConfirmDelete(null)} />
        </> : <NuriButton label={copy.remove} disabled={busy} secondary onPress={() => setConfirmDelete(archive.digest)} />}
      </View>) : <NuriText secondary>{copy.empty}</NuriText>}
    </>}
  </ScrollView>;
}

const styles = StyleSheet.create({
  page: { width: "100%", maxWidth: 840, alignSelf: "center", padding: 22, gap: 14 },
  title: { fontSize: 25, lineHeight: 32, fontWeight: "600" },
  section: { gap: 12, backgroundColor: "#fff9f2", padding: 16, borderRadius: 18 },
  sectionTitle: { fontSize: 19, fontWeight: "600" },
  message: { backgroundColor: "#fffefa", borderRadius: 13, padding: 12, gap: 6 },
  user: { backgroundColor: "#f6e0dc" },
  name: { fontSize: 12, fontWeight: "600" },
});
