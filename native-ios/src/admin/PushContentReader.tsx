import { useEffect, useState } from "react";
import { ActivityIndicator, Linking, Modal, Platform, Pressable, ScrollView, StyleSheet, Text, View } from "react-native";
import { LinearGradient } from "expo-linear-gradient";
import { externalSourceUrl } from "@/src/externalContent";
import { FinalSurface, FinalText, FINAL_COLOR } from "@/src/uiuxfinal/Primitives";
import { ReadingStep } from "@/src/uiuxfinal/Reading";
import { colors } from "@/src/theme";

type Scope = { backend: string; headers: Record<string, string>; userId: string; recordId: string; tz: string };
type Source = { url: string; label?: string; title?: string };
type Card = {
  headline?: string; display_title?: string; title?: string; channel?: string; source_label?: string;
  source_url?: string; thumbnail_url?: string; intro?: string; situation?: string; question?: string;
  summary?: string; body?: string; takeaways?: string[]; caution?: string; key_points?: string;
  sources?: Source[]; sections: { title: string; body: string }[];
};
type Saved = {
  id: string; title: string; content: string; category: string; scheduled_at?: string;
  view: "notification" | "notice_only" | "linked_card"; card: Card | null;
};

export default function PushContentReader(props: Scope) {
  const [opened, setOpened] = useState<Scope | null>(null);
  const open = opened?.headers === props.headers && opened.backend === props.backend &&
    opened.userId === props.userId && opened.recordId === props.recordId;
  return <>
    <Pressable accessibilityRole="button" testID="push-view-content" onPress={() => setOpened(props)} style={s.button}>
      <Text style={s.buttonText}>查看原文</Text>
    </Pressable>
    {open && <Reader {...props} onClose={() => setOpened(null)} />}
  </>;
}

function Reader({ userId, recordId, backend, headers, tz, onClose }: Scope & { onClose: () => void }) {
  const [saved, setSaved] = useState<Saved | null>(null);
  const [error, setError] = useState("");
  const [retry, setRetry] = useState(0);
  useEffect(() => {
    const controller = new AbortController();
    const params = new URLSearchParams({ user_id: userId, record_id: recordId });
    setSaved(null);
    setError("");
    void (async () => {
      try {
        const res = await fetch(backend + "/admin/usage/push-content?" + params, {
          headers, signal: controller.signal, cache: "no-store", redirect: "error",
        });
        if (controller.signal.aborted) return;
        if (!res.ok) {
          setError(res.status === 403 ? "没有查看权限，请重新登录。" : res.status === 404
            ? "未找到该用户的这条推送。" : "暂时无法读取推送原文。");
          return;
        }
        const data: Saved = await res.json();
        if (data.id !== recordId || !["notification", "notice_only", "linked_card"].includes(data.view)) throw Error();
        if (!controller.signal.aborted) setSaved(data);
      } catch {
        if (!controller.signal.aborted) setError("暂时无法读取推送原文。");
      }
    })();
    return () => controller.abort();
  }, [backend, userId, recordId, headers, retry]);

  return <Modal visible transparent onRequestClose={onClose} animationType="none">
    <View style={s.overlay} testID="push-content-reader">
      <LinearGradient colors={["#FFF9F2", "#F8DDDC", "#FFEDE1"]} style={s.phone}>
        <View style={s.bar}>
          <Pressable accessibilityRole="button" accessibilityLabel="返回推送记录" onPress={onClose} style={s.close}>
            <Text style={s.back}>‹</Text>
          </Pressable>
          <FinalText size={18} style={s.bold}>推送</FinalText>
          <Text style={s.meta}>管理员只读</Text>
        </View>
        {error ? <View style={s.center}>
          <Text style={s.meta}>{error}</Text>
          <Pressable accessibilityRole="button" style={s.button} onPress={() => setRetry(n => n + 1)}>
            <Text style={s.buttonText}>重试</Text>
          </Pressable>
        </View> : saved ? <Document data={saved} tz={tz} /> : <ActivityIndicator style={s.center} color={FINAL_COLOR.accent} />}
      </LinearGradient>
    </View>
  </Modal>;
}

function SourceLink({ url, title, video }: { url?: string; title: string; video?: boolean }) {
  const safe = externalSourceUrl(url);
  if (!safe) return null;
  return <Pressable accessibilityRole="link" onPress={() => {
    if (Platform.OS === "web") window.open(safe, "_blank", "noopener,noreferrer");
    else void Linking.openURL(safe);
  }} style={video ? s.play : s.link}>
    <FinalText size={video ? 16 : 14} style={video ? s.playText : s.linkText}>{title}</FinalText>
  </Pressable>;
}

function Cover({ uri, video }: { uri?: string; video: boolean }) {
  const [failed, setFailed] = useState(false);
  const safe = externalSourceUrl(uri);
  if (!safe) return null;
  if (failed || Platform.OS !== "web") return <Text style={s.meta}>封面暂不可用</Text>;
  return <img src={safe} alt={video ? "视频封面" : "文章封面"} referrerPolicy="no-referrer"
    onError={() => setFailed(true)} style={{ width: "100%", aspectRatio: video ? "338/250" : "7/4", objectFit: "cover" }} />;
}

function Document({ data, tz }: { data: Saved; tz: string }) {
  const card = data.card;
  const video = data.category === "youtube_video";
  const heading = card?.headline || card?.display_title || card?.title || data.title;
  const lead = video ? card?.summary || card?.key_points : card?.situation || card?.question || card?.summary;
  const points = card?.takeaways || [];
  const sources = (card?.sources || []).filter(s => externalSourceUrl(s.url));
  const extra = card?.sections || [];
  const stamp = data.scheduled_at ? new Date(data.scheduled_at) : null;
  const reading = [lead, ...points, ...extra.map(x => x.body), card?.body].join("");
  const minutes = Math.max(1, Math.ceil(reading.length / 350));

  return <ScrollView style={{ flex: 1 }} contentContainerStyle={s.page} testID="push-reader-scroll">
    <View style={s.head}>
      {stamp && Number.isFinite(stamp.getTime()) && <Text style={s.meta}>排程 · {stamp.toLocaleString("zh-CN", {
        timeZone: tz, year: "numeric", month: "long", day: "numeric", hour: "2-digit", minute: "2-digit", hour12: false,
      })}</Text>}
      <FinalText selectable size={27} style={s.title}>{heading}</FinalText>
      {card && <Text style={s.meta}>{video ? "Nuri 导读" : "短读"} · 约 {minutes} 分钟</Text>}
    </View>
    {data.view === "notice_only" && <Text style={s.notice}>未找到可核对的原版详情。以下仅为这条通知留存的内容。</Text>}
    <FinalSurface material="reading" contentStyle={s.content}>
      {!card ? <FinalText selectable style={s.body}>{data.content || "这条通知没有留存正文。"}</FinalText> : <>
        <Text style={s.meta}>{sources.length ? "Nuri 整理 · 参考 " + sources.length + " 篇内容" : "Nuri 导读"}</Text>
        {video ? <View style={s.media}>
          <Cover uri={card.thumbnail_url} video />
          <View style={s.mediaBody}>
            <FinalText selectable size={19} style={s.bold}>{card.title || heading}</FinalText>
            {card.channel && <Text style={s.meta}>{card.channel}</Text>}
            <SourceLink video url={card.source_url} title="▶　观看原视频" />
          </View>
        </View> : <Cover uri={card.thumbnail_url} video={false} />}
        {video && (lead || extra.length > 0) && <FinalText size={20} style={s.bold}>本期要点</FinalText>}
        {lead && <FinalText selectable style={s.body}>{lead}</FinalText>}
        {video && !extra.length && card.key_points && card.key_points !== lead &&
          <FinalText selectable style={s.body}>{card.key_points}</FinalText>}
        {!lead && !reading && <FinalText selectable style={s.body}>{card.intro || data.content}</FinalText>}
        {card.body && card.body !== lead && <FinalText selectable style={s.body}>{card.body}</FinalText>}
        {points.map((p, i) => <ReadingStep key={i} index={i} testID={"push-step-" + i}>
          <FinalText selectable style={s.body}>{p}</FinalText>
        </ReadingStep>)}
        {!points.length && extra.map((section, i) => <View key={i} style={{ gap: 6 }}>
          {section.title && <FinalText size={18} style={s.bold}>{section.title}</FinalText>}
          <FinalText selectable style={s.body}>{section.body}</FinalText>
        </View>)}
        {card.caution && <FinalText selectable style={s.body}>{card.caution}</FinalText>}
        {!video && (sources.length ? sources.map((source, i) =>
          <SourceLink key={i} url={source.url} title={(i + 1) + ". " + (source.title || source.label || "参考来源") + " ↗"} />)
          : <SourceLink url={card.source_url} title={(card.source_label || "查看原始来源") + " ↗"} />)}
      </>}
    </FinalSurface>
    {card && <Text style={s.meta}>按关联卡片展示 · 外部来源当前可用性以原站为准</Text>}
  </ScrollView>;
}

const s = StyleSheet.create({
  button: { borderColor: "#DCD2E3", borderWidth: 1, alignSelf: "flex-start", borderRadius: 9,
    paddingHorizontal: 12, minHeight: 36, justifyContent: "center", backgroundColor: "#F8F5FA" },
  buttonText: { color: FINAL_COLOR.accent, fontSize: 13, fontWeight: "600" },
  overlay: { flex: 1, padding: 8, alignItems: "center", justifyContent: "center", backgroundColor: "rgba(37,25,42,.52)" },
  phone: { width: "100%", maxWidth: 430, height: "100%", maxHeight: 895, overflow: "hidden", borderRadius: 26 },
  bar: { flexDirection: "row", alignItems: "center", gap: 6, paddingRight: 22, paddingLeft: 6, paddingTop: 8 },
  close: { width: 42, height: 44, justifyContent: "center", alignItems: "center" },
  back: { color: colors.onSurface, fontSize: 32, lineHeight: 36 },
  center: { flex: 1, justifyContent: "center", alignItems: "center", gap: 10, alignSelf: "center" },
  page: { paddingHorizontal: 12, paddingBottom: 32, gap: 20 },
  head: { paddingHorizontal: 15, gap: 12, paddingTop: 12 },
  content: { gap: 18, padding: 19 },
  meta: { color: FINAL_COLOR.secondary, fontSize: 13, lineHeight: 20, paddingHorizontal: 3 },
  title: { fontWeight: "700", lineHeight: 38, color: "#4E364A" },
  bold: { fontWeight: "700", flex: 1, lineHeight: 27 },
  notice: { color: "#704625", backgroundColor: "#FFF5E8", padding: 12, fontSize: 14, lineHeight: 22, borderRadius: 12 },
  body: { fontSize: 16, lineHeight: 26 },
  media: { borderRadius: 24, backgroundColor: "#FFFEFF", overflow: "hidden" },
  mediaBody: { padding: 16, gap: 13 },
  play: { backgroundColor: FINAL_COLOR.accent, padding: 12, borderRadius: 24, alignItems: "center" },
  playText: { color: "#FFF", fontWeight: "600", lineHeight: 24 },
  link: { paddingVertical: 5 },
  linkText: { color: FINAL_COLOR.accent, lineHeight: 21 },
});
