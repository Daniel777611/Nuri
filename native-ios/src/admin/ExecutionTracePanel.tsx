// Admin-only diagnostics. The API projects safe operational metadata. Never render a
// response object, a server exception or the original input/output of a conversation.
import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { ActivityIndicator, Platform, Pressable, ScrollView, StyleSheet, Text, TextInput, View, useWindowDimensions } from "react-native";
import * as Clipboard from "expo-clipboard";

import { colors, radius, spacing } from "@/src/theme";
import { Collapsible } from "./AdminParts";

type Props = { adminKey: string; backend: string; source: "user" | "testing" | null };
type Kind = "chat" | "push";
const states = { running: "进行中", ok: "成功", partial: "部分完成", error: "失败", skipped: "已跳过" };
const steps = { start: "开始", ok: "完成", error: "失败", timeout: "超时", skip: "跳过", fallback: "降级", info: "信息" };
type State = keyof typeof states;
type Entry = {
  id: string; kind: Kind; started_at: string; status: State; actor: string;
  operation: string; summary: string; elapsed_ms: number | null; event_count: number;
};
type Step = {
  seq: number; at: string; elapsed_ms: number | null; stage: string;
  status: keyof typeof steps; reason: string; details: Record<string, string | number | boolean>;
};
type Page = { items: Entry[]; next_cursor: string | null };
type Trace = Entry & { events: Step[] };
type RecordLog = {
  items: Trace[];
  history_events: { label: string; detail: string; at: string | null }[];
  truncated: boolean;
};
type RecordProps = {
  backend: string; headers: Record<string, string>; userId: string; recordId: string;
} & ({ kind: "chat"; sessionId: string; answer: boolean } | { kind: "push" });
type Filters = { kind: Kind; status: State | ""; query: string };
type Read = (suffix: string, signal: AbortSignal) => Promise<unknown>;

const ink = "#172636", muted = "#526373", accent = "#126962", line = "#D8E1E5";
const mono = Platform.OS === "ios" ? "Menlo" : "monospace";
const palette = {
  ok: ["#DFF4EB", "#14664A", "#78E2BD"], running: ["#DBEBFB", "#245784", "#8EC8FF"],
  error: ["#FFE2E0", "#9A292B", "#FF9C94"], partial: ["#FFF0D0", "#825006", "#FFD187"],
  skipped: ["#EDF1F4", "#4B5967", "#BDCADA"],
};

function tone(status: Step["status"]) {
  if (status === "timeout" || status === "error") return "error";
  if (status === "fallback") return "partial";
  if (status === "start") return "running";
  return status === "ok" ? "ok" : "skipped";
}

const validId = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
const validSearch = /^(?:[ur]-[a-f0-9]{12}|[a-f0-9]{32})$/i;
const record = (value: unknown): value is Record<string, unknown> =>
  !!value && typeof value === "object" && !Array.isArray(value);
const nonnegative = (n: unknown): n is number => typeof n === "number" && Number.isFinite(n) && n >= 0;
const timestamp = (s: unknown) => typeof s === "string" && Number.isFinite(Date.parse(s));
function isEntry(row: unknown, kind: Kind): row is Entry {
  return record(row) && row.kind === kind && typeof row.id === "string" && validId.test(row.id)
    && typeof row.status === "string" && Object.hasOwn(states, row.status) && timestamp(row.started_at)
    && typeof row.actor === "string" && (!row.actor || /^u-[0-9a-f]{12}$/.test(row.actor))
    && typeof row.operation === "string" && typeof row.summary === "string"
    && nonnegative(row.event_count) && Number.isInteger(row.event_count)
    && (row.elapsed_ms === null || nonnegative(row.elapsed_ms));
}
function isPage(data: unknown, kind: Kind): data is Page {
  return record(data) && Array.isArray(data.items) && data.items.length <= 20 && data.items.every(row => isEntry(row, kind))
    && new Set(data.items.map(row => row.id)).size === data.items.length
    && (data.next_cursor === null || typeof data.next_cursor === "string");
}
function isTrace(data: unknown, kind: Kind, expectedId?: string): data is Trace {
  if (!record(data) || !Array.isArray(data.events)) return false;
  const events = data.events;
  return isEntry(data, kind) && (expectedId === undefined || data.id === expectedId)
    && events.every(step => record(step) && nonnegative(step.seq) && Number.isInteger(step.seq)
      && typeof step.stage === "string" && typeof step.reason === "string" && timestamp(step.at)
      && typeof step.status === "string" && Object.hasOwn(steps, step.status) && record(step.details)
      && (step.elapsed_ms === null || nonnegative(step.elapsed_ms)))
    && new Set(events.map(step => step.seq)).size === events.length;
}

function visible(value: string) {
  return value.replace(/[\r\n\t\u202A-\u202E\u2066-\u2069]/g, " ")
    .replace(/\S+@\S+\.\S+|(?:bearer\s+|(?:api[_-]?key|authorization|password|token)\s*[:=]\s*)\S+/gi, "[已隐藏]")
    .replace(/(https?:\/\/[^\s?#]+)[?#]\S*/gi, "$1").slice(0, 300);
}

// Secondary client-side projection: unknown payloads and nested objects never
// become terminal text, even if a future endpoint adds more fields.
const tags = new Set((
  "model provider api call_site source route scope action mode decision type kind channel event_type risk risk_tier " +
  "search_scope search_provider pipeline strategy status code outcome result platform phase component error error_type " +
  "service role category transport variant format stage template policy format_type language locale route_kind search route_mode"
).split(" "));
function fields(details: Step["details"]) {
  return Object.entries(details).flatMap(([key, value]) => {
    if (key === "关联号" && typeof value === "string" && /^r-[0-9a-f]{12}$/.test(value)) return [key + "=" + value];
    if (!/^[a-z][a-z0-9_]{0,35}$/.test(key) || /password|authorization|secret|cookie|api_key|bearer|private|user_id|email/.test(key)) return [];
    if (typeof value === "string") {
      if (!tags.has(key) || !/^[\w.:-]{1,64}$/.test(value)
        || /password|authorization|secret|cookie|api_key|bearer|private|^sk-|^eyJ|https?:|[A-Za-z0-9]{28}/i.test(value)) return [];
    } else if (typeof value !== "boolean" && !(typeof value === "number" && Math.abs(value) < 1e10)) return [];
    return [key + "=" + (typeof value === "boolean" ? (value ? "是" : "否") : value)];
  }).slice(0, 20).join("  ·  ");
}

const reasons: Record<string, string> = {
  accepted: "推送服务已受理", retryable: "失败，可重试", rejected: "服务商拒绝", claimed: "已领取任务",
  source_unavailable: "来源不可用", duplicate: "重复任务", queued: "已入队", not_queued: "未入队",
  no_signals: "没有可用信号", model_failed: "模型调用失败", template_used: "已使用备用模板",
  no_candidate: "没有合适候选", retry_scheduled: "已安排重试", transport_error: "服务商请求异常",
  sent: "已发送", partial: "部分成功", failed: "失败", cancelled: "已取消",
  no_active_device: "没有已授权的活跃设备", type_disabled: "已关闭这类通知", daily_cap: "已达到每日上限",
  all_devices_rejected: "所有设备均被拒绝", retryable_apns_error: "苹果推送服务异常，可重试",
  push_not_configured: "推送服务未配置", policy_blocked: "当前需求或偏好不匹配",
  policy_unavailable: "无法读取推荐条件", prepared: "内容已准备", quiet_hours: "处于静默时段",
  allowed: "检查通过", loaded: "已读取", reachable: "设备可用", accessible: "目标可访问", eligible: "符合条件",
};
function time(iso: string, date = false) {
  const d = new Date(iso);
  const two = (n: number) => String(n).padStart(2, "0");
  const clock = [d.getHours(), d.getMinutes(), d.getSeconds()].map(two).join(":");
  return date ? two(d.getMonth() + 1) + "/" + two(d.getDate()) + " " + clock
    : clock + "." + String(d.getMilliseconds()).padStart(3, "0");
}
function duration(ms: number | null) {
  return ms === null ? "—" : ms < 1000 ? ms + " ms" : (ms / 1000).toFixed(2) + " s";
}
function failure(error: unknown) {
  if (error === 403 || error === 401) return "无查看权限或登录已失效，请重新登录。";
  if (error === 404) return "未找到追踪记录，请刷新列表。";
  if (error === 503) return "所选库的追踪服务暂不可用。";
  return "无法读取追踪记录，请刷新重试。";
}

function Button({ label, onPress, active, disabled, dark }: {
  label: string; onPress: () => void; active?: boolean; disabled?: boolean; dark?: boolean;
}) {
  return <Pressable accessibilityRole="button" accessibilityState={{ selected: active, disabled }}
    disabled={disabled} onPress={onPress}
    style={[s.button, dark && s.darkButton, active && s.active, disabled && s.disabled]}>
    <Text style={[s.buttonText, (active || dark) && s.white]}>{label}</Text>
  </Pressable>;
}

function Badge({ status }: { status: State }) {
  const [backgroundColor, color] = palette[status];
  return <Text style={[s.badge, { backgroundColor, color }]}>{states[status]}</Text>;
}

function Terminal({ trace, follow, stop }: { trace: Trace; follow?: boolean; stop?: () => void }) {
  const [copy, setCopy] = useState("");
  const [focus, setFocus] = useState<number | null>(null);
  const log = useRef<ScrollView>(null);
  const offsets = useRef(new Map<number, number>());
  const problems = trace.events.filter(step => ["error", "timeout", "fallback"].includes(step.status));
  const position = problems.findIndex(step => step.seq === focus);
  const jump = () => {
    stop?.();
    const step = problems[(position + 1) % problems.length];
    setFocus(step.seq);
    log.current?.scrollTo({ y: offsets.current.get(step.seq) ?? 0, animated: true });
  };
  const copyId = async () => {
    try {
      if (!await Clipboard.setStringAsync(trace.id)) throw new Error();
      setCopy("已复制追踪号");
    } catch {
      setCopy("无法复制，请选择上方追踪号手动复制。");
    }
  };
  return <View style={s.terminal} testID="trace-terminal">
    <View style={s.terminalHeader}>
      <View style={s.between}>
        <Text style={s.caption}>执行步骤　TIMELINE</Text>
        <Badge status={trace.status} />
      </View>
      <Text selectable style={s.traceId} testID="trace-id">{trace.id}</Text>
      <Text style={s.light}>{time(trace.started_at, true)} · {visible(trace.actor) || "无账号短码"} · {duration(trace.elapsed_ms)}
        {" · "}{trace.events.length === trace.event_count ? trace.event_count : trace.events.length + "/" + trace.event_count} 步</Text>
      <Text selectable style={s.white}>{visible(trace.operation)}{trace.summary ? "　" + visible(trace.summary) : ""}</Text>
      {trace.event_count > trace.events.length && <Text style={s.light}>仅显示已留存的步骤，部分步骤已省略。</Text>}
      <View style={s.row}>
        <Button dark label="复制追踪号" onPress={() => void copyId()} />
        {problems.length > 0 && <Button dark label={position < 0 ? "定位异常 (" + problems.length + ")"
          : "下一处异常 " + (position + 1) + "/" + problems.length} onPress={jump} />}
      </View>
      {!!copy && <Text accessibilityLiveRegion="polite" style={s.light}>{copy}</Text>}
    </View>
    <ScrollView ref={log} nestedScrollEnabled style={s.log} testID="trace-events"
      onContentSizeChange={() => { if (follow) log.current?.scrollToEnd({ animated: false }); }}>
      {!trace.events.length && <Text style={[s.light, s.pad]}>还没有可见步骤。</Text>}
      {trace.events.map(step => {
        const color = palette[tone(step.status)][2];
        const detail = fields(step.details);
        return <View key={step.seq} testID={"trace-event-" + step.seq}
          onLayout={e => { offsets.current.set(step.seq, e.nativeEvent.layout.y); }}
          style={[s.step, { borderLeftColor: color }, focus === step.seq && !follow && s.focus]}>
          <View style={s.row}>
            <Text style={s.clock}>#{String(step.seq).padStart(2, "0")}　{time(step.at)}</Text>
            <Text style={[s.code, { color }]}>{steps[step.status]}</Text>
            {step.elapsed_ms !== null && <Text style={s.clock}>{duration(step.elapsed_ms)}</Text>}
          </View>
          <Text selectable style={s.eventTitle}>{visible(step.stage)}</Text>
          {!!step.reason && <Text selectable style={[s.light, { color }]}>{Object.hasOwn(reasons, step.reason) ? reasons[step.reason] + " · " + step.reason : visible(step.reason)}</Text>}
          {!!detail && <Text selectable style={s.detail}>{detail}</Text>}
        </View>;
      })}
    </ScrollView>
  </View>;
}

function isRecordLog(data: unknown, kind: Kind): data is RecordLog {
  return record(data) && typeof data.truncated === "boolean" && Array.isArray(data.items)
    && data.items.every(item => isTrace(item, kind))
    && new Set(data.items.map(item => item.id)).size === data.items.length
    && Array.isArray(data.history_events) && data.history_events.every(event =>
      record(event) && typeof event.label === "string" && typeof event.detail === "string"
      && (event.at === null || timestamp(event.at)));
}

async function readTrace(backend: string, headers: Record<string, string>, suffix: string, signal: AbortSignal): Promise<unknown> {
  const response = await fetch(backend + "/admin/execution-traces" + suffix, {
    signal, headers, cache: "no-store", redirect: "error",
  });
  if (!response.ok) throw response.status;
  return response.json();
}

// A response is scoped to the exact message (including assistant messages) or
// notification. Never infer an association from list order or a nearby timestamp.
export function RecordExecutionLog({ children, ...props }: RecordProps & { children?: ReactNode }) {
  const { kind, backend, headers, userId, recordId } = props;
  const sessionId = props.kind === "chat" ? props.sessionId : undefined;
  const title = props.kind === "push" ? "推送日志" : props.answer ? "生成日志" : "对话日志";
  const [opened, setOpened] = useState<RecordProps | null>(null);
  const expanded = opened?.headers === headers && opened.backend === backend && opened.userId === userId
    && opened.recordId === recordId && opened.kind === kind
    && (opened.kind === "push" || opened.sessionId === sessionId);
  const missing = !userId?.trim() || !recordId?.trim() || (kind === "chat" && !sessionId?.trim());
  return <View style={s.stack} testID="record-log">
    <View style={s.row}>
      {children}
      <Pressable accessibilityRole="button" accessibilityState={{ expanded }}
        onPress={() => setOpened(expanded ? null : props)} style={[s.button, expanded && s.active]}>
        <Text style={[s.buttonText, expanded && s.white]}>{(expanded ? "收起" : "查看") + title}</Text>
      </Pressable>
    </View>
    {expanded && (missing ? <Text style={s.meta}>记录标识不完整，无法准确关联日志。</Text>
      : <RecordLogDetail {...props} />)}
  </View>;
}

function RecordLogDetail(props: RecordProps) {
  const { kind, backend, headers, userId, recordId } = props;
  const sessionId = props.kind === "chat" ? props.sessionId : undefined;
  const [log, setLog] = useState<RecordLog | null>(null);
  const [index, select] = useState(0);
  const [error, setError] = useState("");
  const [attempt, retry] = useState(0);
  useEffect(() => {
    const controller = new AbortController();
    const { signal } = controller;
    const params = new URLSearchParams({ kind, user_id: userId, record_id: recordId });
    if (sessionId) params.set("session_id", sessionId);
    void readTrace(backend, headers, "/record?" + params, signal).then(data => {
      if (signal.aborted) return;
      if (!isRecordLog(data, kind)) throw new Error();
      for (const item of data.items) item.events.sort((a, b) => a.seq - b.seq);
      setLog(data);
    }).catch(reason => { if (!signal.aborted) setError(failure(reason)); });
    return () => controller.abort();
  }, [backend, headers, kind, userId, recordId, sessionId, attempt]);

  if (error) return <View style={s.row}>
    <Text accessibilityRole="alert" style={s.error}>{error}</Text>
    <Button label="重试" onPress={() => { setError(""); retry(n => n + 1); }} />
  </View>;
  if (!log) return <ActivityIndicator accessibilityLabel="正在读取执行日志" color={accent} />;
  const trace = log.items[index];
  return <View style={s.stack}>
    {log.truncated && <Text style={s.meta}>记录较多，仅显示部分日志。</Text>}
    {log.items.length > 1 && <View style={s.row}>
      {log.items.map((item, i) => <Button key={item.id} active={index === i} onPress={() => select(i)}
        label={"执行 " + (i + 1) + " · " + visible(item.operation) + " · " + time(item.started_at, true) + " · " + states[item.status]} />)}
    </View>}
    {trace ? <Terminal key={trace.id} trace={trace} /> : <Text style={s.meta}>
      {log.history_events.length ? "仅有留存记录，未留存当时的 AI 执行步骤。" : "未找到留存记录或当时的 AI 执行步骤。"}
    </Text>}
    {log.history_events.length > 0 && <View style={s.history}>
      <Text style={s.operation}>留存记录</Text>
      {log.history_events.map((event, i) => <Text key={i} selectable style={s.meta}>
        {event.at && time(event.at, true) + " · "}{visible(event.label)}　{visible(event.detail)}
      </Text>)}
    </View>}
  </View>;
}

function Records({ read, filters, narrow }: { read: Read; filters: Filters; narrow: boolean }) {
  const { kind, status, query } = filters;
  const [pages, setPages] = useState([""]);
  const [page, setPage] = useState<Page | null>(null);
  const [selected, setSelected] = useState("");
  const [trace, setTrace] = useState<Trace | null>(null);
  const [refresh, setRefresh] = useState(0);
  const [follow, setFollow] = useState(false);
  const [loading, setLoading] = useState(true);
  const [reading, setReading] = useState(false);
  const [listError, setListError] = useState("");
  const [stepError, setStepError] = useState("");
  const [updated, setUpdated] = useState("");
  const active = page?.items.find(row => row.id === selected) ?? page?.items[0];
  const current = trace && trace.id === active?.id ? trace : null;

  useEffect(() => {
    const controller = new AbortController();
    const { signal } = controller;
    const params = new URLSearchParams({ kind, limit: "20" });
    if (status) params.set("status", status);
    if (query) params.set("q", query);
    if (pages.length > 1) params.set("cursor", pages[pages.length - 1]);
    setLoading(true);
    setListError("");
    void read("?" + params, signal).then(data => {
      if (signal.aborted) return;
      if (!isPage(data, kind) || (data.next_cursor && pages.includes(data.next_cursor))) throw new Error();
      setPage(data);
      setStepError("");
      setUpdated(time(new Date().toISOString()).slice(0, 8));
    }).catch(error => {
      if (signal.aborted) return;
      setPage(null);
      setTrace(null);
      setFollow(false);
      setListError(failure(error));
    }).finally(() => { if (!signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [read, kind, query, status, pages, refresh]);

  useEffect(() => {
    if (!active) { setReading(false); return; }
    const controller = new AbortController();
    const { signal } = controller;
    setReading(true);
    setStepError("");
    void read("/" + encodeURIComponent(active.id) + "?kind=" + kind, signal).then(data => {
      if (signal.aborted) return;
      if (!isTrace(data, active.kind, active.id)) throw new Error();
      setTrace({ ...data, events: [...data.events].sort((a, b) => a.seq - b.seq) });
    }).catch(error => {
      if (signal.aborted) return;
      setTrace(null);
      setFollow(false);
      if (error === 401 || error === 403) {
        setPage(null);
        setListError(failure(error));
      } else setStepError(failure(error));
    }).finally(() => { if (!signal.aborted) setReading(false); });
    return () => controller.abort();
  }, [read, kind, active]);

  useEffect(() => {
    if (!follow || loading || reading) return;
    const timer = setInterval(() => {
      if (typeof document === "undefined" || !document.hidden) setRefresh(n => n + 1);
    }, 10_000);
    return () => clearInterval(timer);
  }, [follow, loading, reading]);

  function navigate(trail: string[], live = false) {
    setFollow(live);
    setSelected("");
    setTrace(null);
    setPage(null);
    setLoading(true);
    setStepError("");
    setUpdated("");
    setPages(trail);
  }

  const next = page?.next_cursor;
  return <View style={s.stack}>
    <View style={s.between}>
      <Text style={s.meta}>{loading ? "正在刷新…" : updated && page ? "更新于 " + updated + " · 本地时间" : "本地时间"}</Text>
      <View style={s.row}>
        <Button label="刷新" disabled={loading} onPress={() => setRefresh(n => n + 1)} />
        <Button label={follow ? "暂停跟随" : "跟随最新 · 10s"} active={follow}
          onPress={() => follow ? setFollow(false) : navigate([""], true)} />
      </View>
    </View>
    {listError ? <Text accessibilityRole="alert" style={s.error}>{listError}</Text>
      : !page ? <ActivityIndicator accessibilityLabel="读取执行追踪" color={accent} />
        : !page.items.length ? <Text style={s.meta}>当前条件下暂无追踪记录。</Text>
          : <View style={[s.board, !narrow && s.split]}>
            <View style={[s.sidebar, !narrow && s.rail]}>
              <ScrollView key={pages.length + ":" + follow} nestedScrollEnabled testID="trace-records"
                style={{ maxHeight: narrow ? 158 : 480 }}>
                {page.items.map(row => {
                  const chosen = active?.id === row.id;
                  return <Pressable key={row.id} accessibilityRole="button" accessibilityState={{ selected: chosen }}
                    accessibilityLabel={"查看追踪 " + row.id} testID="trace-record"
                    style={[s.record, chosen && s.chosen]} onPress={() => {
                      setFollow(false);
                      if (!chosen) {
                        setStepError("");
                        setTrace(null);
                        setSelected(row.id);
                      }
                    }}>
                    <View style={s.between}>
                      <Text style={s.time}>{time(row.started_at, true)}</Text>
                      <Badge status={row.status} />
                    </View>
                    <Text numberOfLines={1} style={s.operation}>{visible(row.operation)} · {duration(row.elapsed_ms)}</Text>
                    <Text numberOfLines={1} style={s.meta}>{visible(row.actor) || "无账号短码"} · {row.event_count} 步 · {row.id.slice(0, 8)}</Text>
                  </Pressable>;
                })}
              </ScrollView>
            </View>
            {stepError ? <Text accessibilityRole="alert" style={[s.error, s.flex]}>{stepError}</Text>
              : current ? <Terminal key={current.id} trace={current} follow={follow} stop={() => setFollow(false)} />
                : <ActivityIndicator style={s.flex} accessibilityLabel="正在读取步骤" color={accent} />}
          </View>}
    {(pages.length > 1 || page) && <View style={s.between}>
      <Button label="上一页" disabled={loading || pages.length === 1} onPress={() => navigate(pages.slice(0, -1))} />
      <Text style={s.meta}>第 {pages.length} 页{page ? " · " + page.items.length + " 条" : ""}</Text>
      <Button label="下一页" disabled={loading || !next} onPress={() => { if (next) navigate([...pages, next]); }} />
    </View>}
  </View>;
}

function Console({ adminKey, backend, source }: Props) {
  const narrow = useWindowDimensions().width < 860;
  const [kind, setKind] = useState<Kind>("chat");
  const [status, setStatus] = useState<State | "">("");
  const [draft, setDraft] = useState("");
  const [query, setQuery] = useState("");
  const invalid = !!draft.trim() && !validId.test(draft.trim()) && !validSearch.test(draft.trim());
  const search = () => { if (!invalid) setQuery(draft.trim()); };

  const read = useCallback<Read>(async (suffix, signal) => {
    const headers: Record<string, string> = { "x-admin-key": adminKey };
    if (source) headers["x-nuri-dashboard-source"] = source;
    return readTrace(backend, headers, suffix, signal);
  }, [adminKey, backend, source]);

  return <View style={[s.stack, narrow && s.compact]} testID="trace-console">
    <View style={s.between}>
      <View style={s.row}>
        <Button label="对话 Chat" active={kind === "chat"} onPress={() => setKind("chat")} />
        <Button label="推送 Push" active={kind === "push"} onPress={() => setKind("push")} />
        {narrow && <Text style={s.meta}>{source === "testing" ? "测试库" : source === "user" ? "用户库" : "当前部署"}</Text>}
      </View>
      <View style={s.row}>
        <Button label="全部" active={!status} onPress={() => setStatus("")} />
        {(Object.keys(states) as State[]).map(key =>
          <Button key={key} label={states[key]} active={status === key} onPress={() => setStatus(key)} />)}
      </View>
      {!narrow && <Text style={s.meta}>{source === "testing" ? "测试库" : source === "user" ? "用户库" : "当前部署"} · 仅显示脱敏步骤</Text>}
    </View>
    <View style={s.row}>
      <TextInput value={draft} onChangeText={setDraft} onSubmitEditing={search} returnKeyType="search"
        autoCorrect={false} autoCapitalize="none" maxLength={64} placeholder="追踪号、账号短码或关联号"
        accessibilityLabel="搜索执行追踪" placeholderTextColor={muted} style={s.input} />
      <Button label="查询" disabled={invalid} onPress={search} />
      {!!(draft || query) && <Button label="清除" onPress={() => { setDraft(""); setQuery(""); }} />}
    </View>
    {invalid && <Text style={s.error}>请输入完整追踪号或以 u-、r- 开头的脱敏短码，请勿输入个人信息。</Text>}
    {query && query !== draft.trim() && <Text style={s.meta}>当前查询 · {query}</Text>}
    <Records key={JSON.stringify([kind, status, query])} filters={{ kind, status, query }} read={read} narrow={narrow} />
  </View>;
}

export default function ExecutionTracePanel(props: Props) {
  if (!props.adminKey) return null;
  return <Collapsible title="执行追踪" summary="对话与推送 · Execution traces" testID="execution-traces">
    <Console key={JSON.stringify([props.backend, props.source])} {...props} />
  </Collapsible>;
}

const s = StyleSheet.create({
  stack: { gap: 10 },
  history: { padding: 10, gap: 4, borderRadius: radius.sm, backgroundColor: "#F6FAFB" },
  compact: { marginHorizontal: -12, gap: 8 },
  row: { flexDirection: "row", alignItems: "center", flexWrap: "wrap", maxWidth: "100%", gap: 6 },
  between: { flexDirection: "row", alignItems: "center", flexWrap: "wrap", justifyContent: "space-between", gap: 8 },
  flex: { flexGrow: 1, flexShrink: 1, minWidth: 0 },
  button: { borderWidth: 1, borderColor: line, backgroundColor: "#FFFFFF", borderRadius: radius.sm,
    minHeight: 36, maxWidth: "100%", paddingHorizontal: 9, paddingVertical: 6, justifyContent: "center" },
  buttonText: { fontSize: 13, color: ink, fontWeight: "600" },
  active: { backgroundColor: accent, borderColor: accent },
  disabled: { opacity: 0.45 },
  input: { flexGrow: 1, flexShrink: 1, minWidth: 145, backgroundColor: "#FFFFFF", fontSize: 14,
    color: colors.onSurface, paddingHorizontal: 11, paddingVertical: 8, minHeight: 38, borderWidth: 1,
    borderColor: colors.borderStrong, borderRadius: radius.sm },
  meta: { color: muted, fontSize: 12, lineHeight: 18, flexShrink: 1 },
  error: { color: "#9A292B", fontSize: 13, lineHeight: 20, padding: 10 },
  board: { gap: 10, alignItems: "stretch" },
  split: { flexDirection: "row", alignItems: "flex-start" },
  sidebar: { borderRadius: radius.md, backgroundColor: "#FFFFFF", borderWidth: 1, borderColor: line, overflow: "hidden" },
  rail: { width: 286 },
  record: { gap: 3, paddingVertical: 10, paddingHorizontal: 12, borderBottomWidth: 1,
    borderBottomColor: line, borderLeftWidth: 3, borderLeftColor: "transparent" },
  chosen: { backgroundColor: "#E8F6F2", borderLeftColor: accent },
  time: { fontFamily: mono, fontSize: 12, color: muted },
  operation: { fontSize: 14, lineHeight: 20, color: ink, fontWeight: "600" },
  badge: { paddingHorizontal: 7, paddingVertical: 3, fontSize: 12, fontWeight: "700", borderRadius: radius.sm },
  terminal: { backgroundColor: "#121D2B", borderRadius: radius.md, overflow: "hidden", minWidth: 0, flexShrink: 1, flexGrow: 1 },
  terminalHeader: { padding: 14, gap: spacing.sm, backgroundColor: "#1B2C40" },
  caption: { fontSize: 12, fontWeight: "700", letterSpacing: 1, color: "#BFD2E9" },
  traceId: { fontFamily: mono, color: "#90E7D7", fontSize: 13, lineHeight: 19 },
  darkButton: { backgroundColor: "#293E54", borderColor: "#526A82" },
  white: { color: "#FFFFFF", fontSize: 13, lineHeight: 19 },
  light: { color: "#CFDBEA", fontSize: 13, lineHeight: 19 },
  log: { maxHeight: 390 },
  pad: { padding: 14 },
  step: { gap: 4, marginHorizontal: 10, marginVertical: 6, paddingHorizontal: 10, paddingVertical: 7,
    borderLeftWidth: 2, borderRadius: 2 },
  clock: { fontFamily: mono, color: "#AFC3DA", fontSize: 12, lineHeight: 18 },
  code: { fontSize: 12, fontWeight: "700", lineHeight: 18 },
  focus: { backgroundColor: "#47333C" },
  eventTitle: { color: "#F1F6FF", fontSize: 14, lineHeight: 20, fontWeight: "700" },
  detail: { fontFamily: mono, color: "#ADC9ED", fontSize: 12, lineHeight: 19 },
});
