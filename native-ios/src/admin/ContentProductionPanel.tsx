import { useEffect, useState } from "react";
import { ActivityIndicator, Pressable, StyleSheet, Text, View, useWindowDimensions } from "react-native";

import { colors, radius, spacing } from "@/src/theme";
import { Collapsible, Note } from "./AdminParts";

type Scope = { adminKey: string; backend: string; source: "user" | "testing" | null };
type Query = Scope & { days: number; tz: string };
const groups = {
  post: ["total", "ready", "pending", "empty", "failed"],
  video: ["total", "ready", "pending", "empty", "failed"],
  writing: ["attempts", "legacy", "legacy_errors", "slow_errors"],
  results: ["observed", "ok", "timeout", "skip", "error"],
  art: ["checks", "illustrated", "images"],
  search: ["web", "cache", "stale", "budget", "miss", "web_empty", "offline_miss", "unknown_miss", "errors"],
  prep_post: ["attempts", "ready", "pending", "empty", "skipped", "errors", "other"],
  prep_video: ["attempts", "ready", "pending", "empty", "skipped", "errors", "other"],
  push: ["events", "accepted", "partial", "opened", "pending", "failed", "cancelled"],
} as const;
type Group = keyof typeof groups;
type Counts<G extends Group> = Record<(typeof groups)[G][number], number>;
type Metrics = { [G in Group]: Counts<G> | null };
const sources = { post: "图文卡", video: "视频卡", trace: "生产日志", push: "通知" };
type Source = keyof typeof sources;
type Report = {
  days: number; today: string; as_of: string; source: Scope["source"]; tz: string;
  coverage: Record<Source, { state: "complete" | "truncated" | "partial" | "unavailable"; rows: number | null }>;
  summary: Metrics; daily: (Metrics & { day: string })[];
  pushes: (Counts<"push"> & { label: string })[];
  issues: { label: string; count: number }[];
};

const count = (x: unknown) => typeof x === "number" && Number.isSafeInteger(x) && x >= 0;
const label = (x: unknown) => typeof x === "string" && /^[AI\u3400-\u9fff]{1,32}$/.test(x);
const date = (x: string) => /^\d{4}-\d{2}-\d{2}$/.test(x);
function metrics(m: Metrics) {
  return m && (Object.keys(groups) as Group[]).every(key => {
    const values: Record<string, number> | null = m[key];
    return values === null || (values && groups[key].every(field => count(values[field])));
  });
}
function matches(data: Report, days: number, tz: string, source: Scope["source"]) {
  return data?.days === days && data.tz === tz && data.source === source && date(data.today)
    && Number.isFinite(Date.parse(data.as_of)) && metrics(data.summary)
    && (Object.keys(sources) as Source[]).every(key => {
      const part = data.coverage[key];
      return part && (part.state === "unavailable" ? part.rows === null
        : ["complete", "truncated", "partial"].includes(part.state) && count(part.rows));
    }) && Array.isArray(data.daily) && data.daily.length === days && data.daily[0].day === data.today
    && data.daily.every(row => date(row.day) && metrics(row))
    && Array.isArray(data.pushes) && data.pushes.every(row => label(row.label) && groups.push.every(key => count(row[key])))
    && Array.isArray(data.issues) && data.issues.every(row => label(row.label) && count(row.count));
}

function Chip({ name, active, press }: { name: string; active?: boolean; press: () => void }) {
  return <Pressable accessibilityRole="button" accessibilityState={{ selected: active }}
    style={[s.chip, active && s.active]} onPress={press}>
    <Text style={[s.chipLabel, active && s.light]}>{name}</Text>
  </Pressable>;
}

const text = (n?: number) => n === undefined ? "—" : String(n);
const pair = (a?: number, b?: number) => a === undefined || b === undefined ? "—" : a + "/" + b;
const cards = (m: Metrics) => [pair(m.post?.ready, m.post?.total), pair(m.video?.ready, m.video?.total)];
const trend = {
  日卡: { columns: ["图文就绪/总", "视频就绪/总", "配图数"], cells: (m: Metrics) => [...cards(m), text(m.art?.images)] },
  写作: { columns: ["尝试", "有结果", "超时", "异常"], cells: (m: Metrics) =>
    [m.writing?.attempts, m.results?.observed, m.results?.timeout, m.results?.error].map(text) },
  检索: { columns: ["联网", "缓存", "旧缓存", "未命中"], cells: (m: Metrics) =>
    [m.search?.web, m.search?.cache, m.search?.stale, m.search?.miss].map(text) },
  备稿: { columns: ["图文就绪/尝试", "视频就绪/尝试"], cells: (m: Metrics) =>
    [pair(m.prep_post?.ready, m.prep_post?.attempts), pair(m.prep_video?.ready, m.prep_video?.attempts)] },
  推送: { columns: ["事件", "受理", "打开", "失败"], cells: (m: Metrics) =>
    [m.push?.events, m.push?.accepted, m.push?.opened, m.push?.failed].map(text) },
};
type Tab = keyof typeof trend;

function Row({ name, values, heading, highlight }: { name: string; values: string[]; heading?: boolean; highlight?: boolean }) {
  return <View style={[s.line, heading && s.head, highlight && s.highlight]}>
    <Text style={[s.name, heading && s.muted]}>{name}</Text>
    {values.map((v, i) => <Text key={i} style={[s.cell, heading && s.muted, highlight && s.emphasis]}>{v}</Text>)}
  </View>;
}

function Trend({ data }: { data: Report }) {
  const [tab, setTab] = useState<Tab>("日卡");
  const view = trend[tab];
  return <View style={s.stack} testID="production-trend">
    <View style={s.wrap}>
      <Text style={s.title}>按日趋势</Text>
      {(Object.keys(trend) as Tab[]).map(key => <Chip key={key} name={key} active={tab === key} press={() => setTab(key)} />)}
    </View>
    <View style={s.table}>
      <Row heading name="日期" values={view.columns} />
      {data.daily.map((day, i) => <Row key={day.day} name={i ? day.day.slice(5).replace("-", "/") : "今天"}
        values={view.cells(day)} highlight={i === 0} />)}
    </View>
  </View>;
}

function Overview({ data }: { data: Report }) {
  const m = data.summary;
  const highlights = [
    ["图文就绪 / 卡", cards(m)[0]], ["视频就绪 / 卡", cards(m)[1]],
    ["写作超时 / 结果", pair(m.results?.timeout, m.results?.observed)], ["受理 / 通知", pair(m.push?.accepted, m.push?.events)],
  ];
  const { writing: w, results: r, art: a, search: q, push } = m;
  return <View style={s.stack} testID="production-report">
    <Text style={s.caption}>{data.daily[data.days - 1].day}{data.days > 1 ? " 至 " + data.today : ""} · {data.tz}
      {" · 更新于 "}{new Date(data.as_of).toLocaleTimeString("zh-CN", { timeZone: data.tz, hourCycle: "h23" })}</Text>
    {(Object.keys(sources) as Source[]).map(key => {
      const { state, rows } = data.coverage[key];
      if (state === "complete") return null;
      return <Text key={key} style={s.warning}>{sources[key]}{state === "unavailable" ? "暂不可读" :
        state === "truncated" ? "达到上限，仅统计最近 " + rows + " 条" : "数据不完整，仅统计可读部分"}。</Text>;
    })}
    <View style={s.wrap}>
      {highlights.map(([name, value]) => <View key={name} style={s.metric}>
        <Text style={s.caption}>{name}</Text><Text style={s.value}>{value}</Text>
      </View>)}
    </View>
    <Text style={s.caption}>“—” 表示缺少可用记录。按日卡、日志步骤和通知事件分别计数。</Text>
    <Trend data={data} />
    <View style={s.section}>
      <Text style={s.title}>日卡与提前备稿</Text>
      {(["post", "video"] as const).map(kind => {
        const c = m[kind], p = kind === "post" ? m.prep_post : m.prep_video;
        return <View key={kind} style={s.block}>
          <Text style={s.body}>{sources[kind]}　{c ? "就绪 " + c.ready + " · 等待 " + c.pending + " · 空 " + c.empty + " · 失败 " + c.failed : "—"}</Text>
          <Text style={s.caption}>提前备稿　{p ? "就绪 " + p.ready + "/" + p.attempts + " · 等待 " + p.pending + " · 空 " + p.empty +
            " · 跳过 " + p.skipped + " · 异常 " + p.errors + " · 其他 " + p.other : "—"}</Text>
        </View>;
      })}
    </View>
    <View style={s.section} testID="production-writing">
      <Text style={s.title}>写作与来源</Text>
      <Text style={s.body}>写作尝试 {text(w?.attempts)} · 明确结果 {text(r?.observed)} · 超时 {text(r?.timeout)}</Text>
      <Text style={s.caption}>通过 {text(r?.ok)} · 异常 {text(r?.error)} · 跳过 {text(r?.skip)} · 缺结果 {text(w?.legacy)}</Text>
      {!!w?.legacy && <Text style={s.caption}>旧版调用异常 {w.legacy_errors}，其中耗时至少 35 秒 {w.slow_errors} 次，未计入明确超时。</Text>}
      <Text style={s.body}>配图核对 {text(a?.checks)} 次 · 有图 {text(a?.illustrated)} 次 · 合计 {text(a?.images)} 张</Text>
      <Text style={s.body}>联网尝试 {text(q?.web)} · 缓存 {text(q?.cache)} · 旧缓存 {text(q?.stale)}</Text>
      <Text style={s.caption}>联网零命中 {text(q?.web_empty)} · 禁搜无缓存 {text(q?.offline_miss)} · 未知来源未命中 {text(q?.unknown_miss)}</Text>
      <Text style={s.caption}>未命中合计 {text(q?.miss)} · 预算不足 {text(q?.budget)} · 检索异常 {text(q?.errors)}</Text>
    </View>
    <View style={s.section} testID="production-issues">
      <Text style={s.title}>失败与跳过 · 按步骤</Text>
      {data.issues.length ? <View style={s.wrap}>{data.issues.map(item =>
        <Text key={item.label} style={s.issue}>{item.label}　{item.count}</Text>)}</View>
        : <Text style={s.caption}>没有可见的异常原因记录。</Text>}
    </View>
    <View style={s.stack} testID="production-pushes">
      <Text style={s.title}>各类推送 · 按通知事件</Text>
      <View style={s.table}>
        <Row heading name="类型" values={trend.推送.columns} />
        <Row highlight name="合计" values={trend.推送.cells(m)} />
        {data.pushes.map(p => <Row key={p.label} name={p.label} values={[p.events, p.accepted, p.opened, p.failed].map(text)} />)}
      </View>
      <Text style={s.caption}>受理含部分受理 {text(push?.partial)} 条 · 待发送 {text(push?.pending)} · 已取消 {text(push?.cancelled)}</Text>
      <Text style={s.caption}>AI 关怀含可能的模板回退。受理只表示服务商已接收。打开按有记录的通知去重，归入排程日。</Text>
    </View>
    <Note>统计所选库全部记录，含内部账号。日卡按保存的用户当地日期，日志按执行开始、通知按排程时间换算为上方时区。一次推送执行内，写作启动、写作器模型调用、写作结果取三者次数的最大值，重试另计。超时只看明确结果。配图只计核对记录。联网尝试含失败及明确联网的零命中。未知未命中不计联网。一次执行可包含多个失败步骤。备稿就绪不代表已推送。日志留存期和旧版埋点会影响覆盖。</Note>
  </View>;
}

function Readout({ backend, adminKey, source, days, tz }: Query) {
  const [data, setData] = useState<Report>();
  const [error, setError] = useState("");
  useEffect(() => {
    const controller = new AbortController();
    const { signal } = controller;
    const headers: Record<string, string> = { "x-admin-key": adminKey };
    if (source) headers["x-nuri-dashboard-source"] = source;
    const params = new URLSearchParams({ days: String(days), tz });
    async function read() {
      try {
        const response = await fetch(backend + "/admin/content-production?" + params, {
          headers, signal, cache: "no-store", redirect: "error",
        });
        if (!response.ok) throw response.status;
        const report: Report = await response.json();
        if (!matches(report, days, tz, source)) throw new Error();
        if (!signal.aborted) setData(report);
      } catch (problem) {
        if (!signal.aborted) setError(problem === 401 || problem === 403 ? "后台权限已失效，请重新登录。"
          : "当前来源的生产数据暂不可读，请刷新重试。");
      }
    }
    void read();
    return () => controller.abort();
  }, [backend, adminKey, source, days, tz]);
  if (error) return <Text style={s.warning} accessibilityRole="alert">{error}</Text>;
  return data ? <Overview data={data} /> : <ActivityIndicator accessibilityLabel="正在读取内容生产统计" color={accent} />;
}

function Panel(props: Scope) {
  const narrow = useWindowDimensions().width < 600;
  const [days, setDays] = useState(7);
  const [tz, setTz] = useState("America/Chicago");
  const [attempt, reload] = useState(0);
  return <View style={[s.stack, narrow && s.narrow]} testID="production-panel">
    <View style={s.wrap}>
      {[1, 7, 14].map(n => <Chip key={n} name={n === 1 ? "今天" : "近 " + n + " 天"}
        active={days === n} press={() => setDays(n)} />)}
      <Chip name="刷新" press={() => reload(v => v + 1)} />
    </View>
    <View style={s.wrap}>
      <Text style={s.caption}>{props.source === "testing" ? "测试库" : props.source === "user" ? "用户库" : "当前部署"}</Text>
      {[["美西", "America/Los_Angeles"], ["美中", "America/Chicago"], ["美东", "America/New_York"], ["北京", "Asia/Shanghai"]]
        .map(([name, zone]) => <Chip key={zone} name={name} active={tz === zone} press={() => setTz(zone)} />)}
    </View>
    <Readout key={days + tz + attempt} {...props} days={days} tz={tz} />
  </View>;
}

export default function ContentProductionPanel(props: Scope) {
  if (!props.adminKey) return null;
  return <Collapsible title="内容生产监控" summary="日卡 · 写作 · 推送" testID="content-production">
    <Panel key={JSON.stringify([props.backend, props.source])} {...props} />
  </Collapsible>;
}

const accent = "#13685F", line = "#D7E3E1", ink = "#193435", muted = "#54676C";
const s = StyleSheet.create({
  stack: { gap: 10, minWidth: 0 },
  narrow: { marginHorizontal: -10 },
  wrap: { flexDirection: "row", flexWrap: "wrap", gap: 6, alignItems: "center" },
  chip: { borderColor: line, backgroundColor: "#FFFFFF", borderWidth: 1, borderRadius: radius.sm,
    paddingHorizontal: 9, minHeight: 34, justifyContent: "center" },
  active: { backgroundColor: accent, borderColor: accent },
  chipLabel: { color: ink, fontSize: 13, fontWeight: "600" },
  light: { color: "#FFFFFF" },
  metric: { flexBasis: 119, minWidth: 0, flexGrow: 1, backgroundColor: "#E8F5F0",
    borderRadius: radius.md, padding: 10, gap: 3 },
  value: { fontSize: 20, fontWeight: "700", color: accent, fontVariant: ["tabular-nums"] },
  section: { borderColor: line, borderWidth: 1, padding: 12, borderRadius: radius.md, gap: spacing.sm, backgroundColor: "#FFFFFF" },
  block: { gap: 3 },
  title: { color: colors.onSurface, fontWeight: "700", fontSize: 14, lineHeight: 21 },
  body: { color: ink, fontSize: 13, lineHeight: 20 },
  caption: { color: muted, fontSize: 12, lineHeight: 18 },
  warning: { color: "#893518", backgroundColor: "#FFEFDB", padding: 8, borderRadius: radius.sm, fontSize: 13, lineHeight: 19 },
  issue: { color: "#814017", backgroundColor: "#FFF1E5", paddingVertical: 5, paddingHorizontal: 8, fontSize: 12,
    borderRadius: radius.sm, maxWidth: "100%" },
  table: { backgroundColor: "#FFFFFF", borderRadius: radius.md, borderWidth: 1, borderColor: line, overflow: "hidden" },
  line: { flexDirection: "row", alignItems: "center", paddingVertical: 8, paddingHorizontal: 7, minHeight: 35,
    borderTopWidth: StyleSheet.hairlineWidth, borderColor: line },
  head: { backgroundColor: "#F2F6F7", borderTopWidth: 0 },
  highlight: { backgroundColor: "#E8F5F0" },
  name: { color: ink, width: 56, fontSize: 12, fontWeight: "600" },
  cell: { flex: 1, minWidth: 0, color: ink, fontSize: 12, textAlign: "right", fontVariant: ["tabular-nums"] },
  muted: { color: muted },
  emphasis: { color: accent, fontWeight: "700" },
});
