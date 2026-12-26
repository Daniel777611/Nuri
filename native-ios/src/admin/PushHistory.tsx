import { useEffect, useState } from "react";
import { ActivityIndicator, Linking, Platform, Pressable, ScrollView, StyleSheet, Text, View } from "react-native";

import { colors, radius, spacing } from "@/src/theme";
import { externalSourceUrl } from "@/src/externalContent";
import { RecordExecutionLog } from "./ExecutionTracePanel";
import PushContentReader from "./PushContentReader";

type Card = {
  title?: string; headline?: string; display_title?: string; source_label?: string;
  channel?: string; source_url?: string; takeaways?: string[]; question?: string;
  situation?: string; excerpt?: string; why_this?: string; caution?: string; key_points?: string;
  intro?: string; body?: string; summary?: string; hook_line?: string;
  type_label?: string; topic_label?: string;
  sources?: { title?: string; label?: string; url: string }[];
};
type Entry = {
  id: string; day: string; category: string; title: string; body: string; full_content: string;
  status: string; scheduled_at: string | null; sent_at: string | null;
  opened_at: string | null; open_source: string | null; system_push_opened_at: string | null;
  has_card: boolean; card: Card | null;
};
type History = {
  items: Entry[]; days: string[]; total: number; sent_count: number; page: number;
  pages: number; limited: boolean; warnings: string[];
};
type Props = {
  userId: string; day?: string; tz: string; backend: string; headers: Record<string, string>;
};

const category: Record<string, string> = {
  article: "每日文章", youtube_video: "每日视频", care: "NURI 关怀", community: "社区通知",
  nearby_activity: "附近活动", email: "每日邮件", learning_card: "知识卡片", system: "系统通知",
  reminder: "提醒", task: "任务", chat: "对话", follow_up: "跟进",
};
const statusLabel: Record<string, string> = {
  sent: "推送服务已受理", partial: "部分设备已受理", queued: "等待发送", processing: "发送中",
  cancelled: "已取消", failed: "发送失败", email: "邮件已发出",
};

function Control({ label, onPress, active, disabled }: {
  label: string; onPress: () => void; active?: boolean; disabled?: boolean;
}) {
  return <Pressable accessibilityRole="button" accessibilityState={{ selected: active, disabled }}
    onPress={onPress} disabled={disabled} style={[s.control, active && s.selected, disabled && s.disabled]}>
    <Text style={s.controlLabel}>{label}</Text>
  </Pressable>;
}

function SavedCard({ card, label }: { card: Card; label: string }) {
  const title = card.headline || card.display_title || card.title;
  const source = [card.source_label, card.channel, card.topic_label, card.type_label].filter(Boolean).join(" · ");
  const sources = card.sources?.length ? card.sources : [{ url: card.source_url, title: "查看来源", label: "" }];
  return <View style={s.card} testID="push-history-card">
    <Text style={s.meta}>关联{label}{source ? " · " + source : ""}</Text>
    {title ? <Text selectable style={s.title}>{title}</Text> : null}
    {card.display_title && card.title && card.title !== title ? <Text selectable style={s.meta}>{card.title}</Text> : null}
    {[card.question, card.situation, card.intro, card.key_points, card.summary, card.body, card.hook_line]
      .map((text, index) => text ? <Text key={index} selectable style={s.body}>{text}</Text> : null)}
    {card.takeaways?.map((point, index) => <Text key={index} selectable style={s.body}>• {point}</Text>)}
    {card.excerpt ? <Text selectable style={s.body}>“{card.excerpt}”</Text> : null}
    {card.why_this ? <Text selectable style={s.body}>推荐理由　{card.why_this}</Text> : null}
    {card.caution ? <Text selectable style={s.body}>提示　{card.caution}</Text> : null}
    {sources.map((ref, index) => {
      const url = externalSourceUrl(ref.url);
      return url ? <Pressable key={index} accessibilityRole="link" onPress={() => void Linking.openURL(url)}>
        <Text style={s.link}>{[ref.label, ref.title].filter(Boolean).join(" · ") || "查看来源"} ↗</Text>
      </Pressable> : null;
    })}
  </View>;
}

function Notification({ entry, tz, limited, backend, headers, userId }: Props & { entry: Entry; limited: boolean }) {
  const mail = entry.status === "email";
  const sent = mail || entry.status === "sent" || entry.status === "partial";
  const clock = (value: string, date = false) => new Date(value).toLocaleString("zh-CN", {
    timeZone: tz, hourCycle: "h23", hour: "2-digit", minute: "2-digit",
    ...(date ? { year: "numeric", month: "2-digit", day: "2-digit" } as const : {}),
  });
  const source = entry.open_source === "inbox" ? "通知历史" : entry.open_source === "system_push" ? "系统推送" : "";
  const label = category[entry.category] ?? "通知";
  return <View style={s.entry} testID="push-history-entry">
    <View style={s.line}>
      <Text style={s.kind}>{label}　{entry.sent_at ? clock(entry.sent_at)
        : entry.scheduled_at ? "排程 " + clock(entry.scheduled_at) : ""}</Text>
      <Text style={[s.badge, !sent && s.inactive]}>{statusLabel[entry.status] ?? "状态未知"}</Text>
    </View>
    {entry.title ? <Text selectable style={s.title}>{entry.title}</Text> : null}
    {entry.body ? <Text selectable style={s.body}>{entry.body}</Text> : null}
    {entry.full_content && entry.full_content !== entry.body ? (
      <View style={s.more}>
        <Text style={s.meta}>打开后的正文</Text>
        <Text selectable style={s.body}>{entry.full_content}</Text>
      </View>
    ) : null}
    {mail ? <Text style={s.meta}>邮件原文未留存。</Text> : null}
    {entry.card ? <SavedCard card={entry.card} label={mail ? "卡片" : label} />
      : entry.has_card && !limited ? <Text style={s.meta}>关联卡片已不可用。</Text> : null}
    {sent && !mail ? <Text style={s.meta}>
      {entry.system_push_opened_at && entry.system_push_opened_at !== entry.opened_at
        ? "系统通知点开 " + clock(entry.system_push_opened_at, true) + " · " : ""}
      {entry.opened_at ? "内容打开 " + clock(entry.opened_at, true) + (source ? "（" + source + "）" : "") : "暂无内容打开记录"}
    </Text> : null}
    {!mail && <RecordExecutionLog kind="push" backend={backend} headers={headers} userId={userId} recordId={entry.id}>
      <PushContentReader backend={backend} headers={headers} userId={userId} recordId={entry.id} tz={tz} />
    </RecordExecutionLog>}
  </View>;
}

export default function PushHistory({ userId, day: initialDay, tz, backend, headers }: Props) {
  const [day, setDay] = useState(initialDay ?? "");
  const [onlySent, setOnlySent] = useState(true);
  const [page, setPage] = useState(1);
  const [reload, setReload] = useState(0);
  const [result, setResult] = useState<History | null>(null);
  const [error, setError] = useState("");
  useEffect(() => {
    const controller = new AbortController();
    const params = new URLSearchParams({ user_id: userId, tz, page: String(page), sent_only: String(onlySent) });
    if (day) params.set("day", day);
    setError("");
    setResult(null);
    async function load() {
      try {
        const response = await fetch(backend + "/admin/usage/push-history?" + params, {
          headers, signal: controller.signal, cache: "no-store",
        });
        if (!response.ok) {
          if (!controller.signal.aborted) setError(response.status === 403 ? "后台权限已失效，请重新登录。" : "推送记录读取失败。");
          return;
        }
        const data: History = await response.json();
        if (!controller.signal.aborted) setResult(data);
      } catch {
        if (!controller.signal.aborted) setError("无法连接推送记录服务。");
      }
    }
    void load();
    return () => controller.abort();
  }, [backend, headers, userId, tz, day, page, onlySent, reload]);

  function selectDay(next: string) {
    setDay(next);
    setPage(1);
  }
  const dates = result?.days ?? [];
  const options = day && !dates.includes(day) ? [day, ...dates] : dates;
  const count = result ? (onlySent ? result.sent_count : result.total) : 0;
  return <View style={s.container} testID="push-history">
    <View style={s.controls}>
      {Platform.OS === "web" ? (
        <select aria-label="推送日期" value={day} onChange={(event) => selectDay(event.target.value)}
          style={{ minHeight: 36, borderRadius: 8, border: "1px solid " + colors.border, padding: "0 8px",
            color: colors.onSurface, backgroundColor: "#FFFFFF", fontSize: 13, cursor: "pointer" }}>
          <option value="">全部日期</option>
          {options.map((d) => <option key={d} value={d}>{d}</option>)}
        </select>
      ) : <ScrollView horizontal>
        <Control label="全部日期" active={!day} onPress={() => selectDay("")} />
        {options.map((d) => <Control key={d} label={d} active={day === d} onPress={() => selectDay(d)} />)}
      </ScrollView>}
      <Control label="已发送" active={onlySent} onPress={() => { setOnlySent(true); setPage(1); }} />
      <Control label="全部状态" active={!onlySent} onPress={() => { setOnlySent(false); setPage(1); }} />
    </View>
    {error ? <View style={s.controls}>
      <Text accessibilityRole="alert" style={s.meta}>{error}</Text>
      <Control label="重试" onPress={() => setReload((n) => n + 1)} />
    </View> : !result ? <ActivityIndicator color={colors.brand} accessibilityLabel="正在读取推送" /> : <>
      <Text style={s.meta}>{onlySent ? "已发送 " + count + " 条" : "共 " + count + " 条，已发送 " + result.sent_count + " 条"} · {tz} · 设备是否收到需另行确认。缺少发送时间时按排程归日。</Text>
      {result.limited ? <Text style={s.notice}>测试库列表仅展示摘要，可点查看原文读取已保存的详情，不含邮件。</Text> : null}
      {result.warnings.length > 0 ? <Text style={s.notice}>部分历史或卡片未能读取，当前记录可能不完整。</Text> : null}
      <ScrollView key={day + ":" + onlySent + ":" + result.page} style={s.scroll} contentContainerStyle={s.stack}>
        {!result.items.length ? <Text style={s.meta}>{onlySent && result.total
          ? "没有已发送的推送。切换到“全部状态”可查看其他记录。" : "该时段暂无推送记录。"}</Text> : null}
        {result.items.map((entry, index) => <View key={entry.id} style={s.stack}>
          {entry.day !== result.items[index - 1]?.day ? <Text style={s.date}>{entry.day}</Text> : null}
          <Notification entry={entry} tz={tz} limited={result.limited} backend={backend} headers={headers} userId={userId} />
        </View>)}
      </ScrollView>
      {result.pages > 1 ? <View style={s.controls}>
        <Control label="上一页" disabled={result.page <= 1} onPress={() => setPage(result.page - 1)} />
        <Text style={s.meta}>{result.page} / {result.pages}</Text>
        <Control label="下一页" disabled={result.page >= result.pages} onPress={() => setPage(result.page + 1)} />
      </View> : null}
    </>}
  </View>;
}

const s = StyleSheet.create({
  container: { flex: 1, minHeight: 0, gap: spacing.sm },
  controls: { flexDirection: "row", flexWrap: "wrap", alignItems: "center", gap: 6 },
  control: { borderWidth: 1, borderColor: colors.border, paddingHorizontal: 10, minHeight: 36, borderRadius: radius.sm, justifyContent: "center" },
  controlLabel: { fontSize: 13, color: colors.onSurface, fontWeight: "600" },
  selected: { backgroundColor: colors.brandTertiary, borderColor: colors.brand },
  disabled: { opacity: 0.4 },
  scroll: { flex: 1, minHeight: 0 },
  stack: { gap: 10, paddingBottom: 2 },
  date: { color: colors.onSurface, fontSize: 15, fontWeight: "700", marginTop: 4 },
  entry: { backgroundColor: "#FFFFFF", borderRadius: radius.md, borderColor: colors.border, borderWidth: 1, padding: 14, gap: 8 },
  line: { flexDirection: "row", alignItems: "center", flexWrap: "wrap", justifyContent: "space-between", gap: 6 },
  kind: { fontSize: 13, fontWeight: "700", color: colors.brand },
  badge: { color: "#236452", backgroundColor: "#E6F4ED", fontSize: 12, paddingVertical: 4, paddingHorizontal: 8, borderRadius: 8 },
  inactive: { color: "#7C4E18", backgroundColor: "#FFF1D9" },
  title: { color: colors.onSurface, fontSize: 16, lineHeight: 23, fontWeight: "700" },
  body: { color: colors.onSurface, fontSize: 14, lineHeight: 22 },
  meta: { color: colors.muted, fontSize: 12, lineHeight: 18 },
  more: { gap: 3 },
  card: { gap: 6, padding: 12, borderRadius: radius.sm, backgroundColor: "#F7F3FA" },
  link: { color: colors.brand, fontWeight: "600", fontSize: 13, paddingVertical: 4, textDecorationLine: "underline" },
  notice: { color: "#804B27", fontSize: 12, lineHeight: 18 },
});
