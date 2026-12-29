// The usage dashboard at the top of /admin: how many testers, who came back,
// how long they stayed, how much they talked, and about what.
//
// Reads GET /admin/usage/overview, which does all the arithmetic; this file
// only lays it out. Admin screens are not translated (see src/i18n).
import { useCallback, useEffect, useMemo, useState } from "react";
import { Ionicons } from "@expo/vector-icons";
import { CommunityReportsPanel } from "./CommunityReportsPanel";
import {
  ActivityIndicator,
  Linking,
  Pressable,
  ScrollView,
  StyleSheet,
  Text,
  TextInput,
  View,
} from "react-native";

import { colors, radius, spacing } from "@/src/theme";
import { Collapsible, Note } from "./AdminParts";
import ExecutionTracePanel from "./ExecutionTracePanel";
import ContentProductionPanel from "./ContentProductionPanel";
import UserDetailDashboard, { type DetailTab } from "./ConversationReview";
import { MODULE_LABELS, SUBGROUP_LABELS, includesMetric, knownMetrics, metricFor, type FeatureGroup, type Metric } from "./FeatureUsageMetrics";

// ── Types (mirror backend/usage_dashboard.py build_overview) ────────────────
type FeatureActions = Record<string, number>;
type DayCell = {
  turns: number;
  online_seconds: number;
  visits: number;
  first_seen: string | null;
  last_seen: string | null;
  features?: Record<string, FeatureActions>;
};
type UsageUser = {
  id: string;
  email: string;
  nickname: string;
  created_at: string;
  is_internal: boolean;
  days_active: number;
  days_chatted: number;
  turns: number;
  online_seconds: number;
  visits: number;
  last_seen_at: string | null;
  by_day: Record<string, DayCell>;
};
type Daily = {
  day: string;
  active_users: number;
  chatting_users: number;
  turns: number;
  online_seconds: number;
  visits: number;
  new_users: number;
};
type RegistrationDay = {
  day: string;
  users: { id: string; email: string | null; nickname: string; created_at: string; verified: boolean }[];
};
type PushRow = {
  id: string;
  user_id: string;
  user: string;
  email: string | null;
  category: string;
  title: string;
  body: string;
  scheduled_at: string | null;
  sent_at: string | null;
  last_sent_at?: string | null;
  opened_at: string | null;
  open_source?: "system_push" | "inbox" | "unknown" | null;
  system_push_opened_at?: string | null;
  status: string;
  delivery_status: "accepted" | "partial" | "rejected" | "not_attempted";
  platforms: string[];
};
type Overview = {
  tz: string;
  days: string[];
  tracking_since: string | null;
  visits_available: boolean;
  truncated: string[];
  testers: {
    total: number;
    unverified: number;
    internal: number;
    active_today: number;
    chatted_today: number;
    active_in_window: number;
    new_in_window: number;
  };
  daily: Daily[];
  hours: { turns: number[]; visits: number[] };
  users: UsageUser[];
  registrations?: RegistrationDay[];
  pushes?: PushRow[];
  pushes_available?: boolean;
  push_tracking_since?: string | null;
  daily_posts?: DailyPosts;
  search_usage?: SearchUsage;
  topics: {
    categories: { key: string; label: string; turns: number; share: number }[];
    top: { topic: string; turns: number }[];
    labelled_turns: number;
    unlabelled_turns: number;
  };
};

type DailyPostDay = {
  day: string; ready: number; empty: number; failed: number;
  opened: number; source_clicks: number; chats: number;
};
type DailyPostRow = {
  day: string; user: string; email: string; headline: string; source_label: string;
  source_url: string; platform: string; author_kind: string; basis: string;
  has_excerpt: boolean; opened: boolean; source_clicked: boolean; chat: boolean;
};
type DailyPosts = {
  days: DailyPostDay[];
  totals: Omit<DailyPostDay, "day">;
  recent: DailyPostRow[];
  basis: Record<string, number>;
  platforms: Record<string, number>;
} | null;

type SearchCounts = { posts: number; videos: number; chats: number; total: number };
type SearchUsage = {
  accounts: (SearchCounts & { id: string; email: string; nickname: string; is_test: boolean })[];
  totals: SearchCounts;
} | null;

type SpendSplit = { key: "chat" | "cards" | "other"; label: string; tokens: number; share: number };
type QuotaPeriod = { period_start: string; turns: number; tokens: number; split: SpendSplit[] };
type QuotaIncident = QuotaPeriod & {
  exhausted_at: string;
  last_failure_at: string;
  failed_turns: number;
  recovered_at: string | null;
};
type QuotaReport = {
  days: number;
  since: string;
  incidents: QuotaIncident[];
  current: QuotaPeriod | null;
  truncated: string[];
};

// Mirrors backend/openai_billing.py summarize.
type CostDay = {
  day: string; usd: number; input_tokens: number; output_tokens: number;
  cached_tokens: number; requests: number; logged_tokens: number | null;
};
type CostReport =
  | { configured: false }
  | {
      configured: true;
      days: number;
      since: string;
      until: string;
      month_start: string;
      total_usd: number;
      month_to_date_usd: number;
      daily: CostDay[];
      projects: { id: string; name: string; usd: number; share: number }[];
      line_items: { name: string; usd: number; share: number }[];
      usage: { input_tokens: number; cached_tokens: number; output_tokens: number; requests: number; cached_share: number };
      logged: { tokens: number; unlogged_tokens: number; unlogged_share: number } | null;
      turns: number | null;
      usd_per_turn: number | null;
      target_usd_per_turn: number;
      fetched_at: string;
      truncated: string[];
      warnings?: string[];
    };

type FeedbackReport = {
  days: number;
  filter: "like" | "dislike" | null;
  totals: { all: number; like: number; dislike: number; training_eligible: number };
  rows: {
    id: string; rating: "like" | "dislike"; updated_at: string;
    training_eligible: boolean; review_status: string; user: string; email: string;
    prompt: string | null; response: string; message_id: string;
  }[];
};

// ── Encoding ─────────────────────────────────────────────────────────────────
// Every chart here is a single series, so one mark color; identity comes from
// the title. The heatmap is magnitude: one hue, light -> dark (the validated
// default sequential blue ramp). "Online, didn't chat" is a neutral gray so it
// never reads as a small number of turns.
const MARK = colors.brandPrimary;
const RAMP = ["#b7d3f6", "#86b6ef", "#5598e7", "#256abf", "#104281"];
const RAMP_BINS = [
  { max: 2, label: "1–2" },
  { max: 5, label: "3–5" },
  { max: 10, label: "6–10" },
  { max: 20, label: "11–20" },
  { max: Infinity, label: "21+" },
];
const PRESENT_ONLY = "#e4e2dc";
// Who spent the tokens: identity, so categorical, in fixed slot order (the
// first three slots of the validated default palette; aqua is under 3:1 on
// white, so every share also prints as a number).
const SPEND_COLORS: Record<SpendSplit["key"], string> = {
  chat: "#2a78d6",
  cards: "#eb6834",
  other: "#1baf7a",
};

function fmtTokens(v: number): string {
  if (v >= 1_000_000) return `${(v / 1_000_000).toFixed(2)}M`;
  if (v >= 1_000) return `${(v / 1_000).toFixed(1)}k`;
  return String(v);
}
const INK = colors.onSurface;
const INK_SECONDARY = colors.onSurfaceTertiary;
const INK_MUTED = colors.muted;

function binFor(turns: number): number {
  return RAMP_BINS.findIndex((b) => turns <= b.max);
}

const WINDOWS = [7, 14, 30] as const;

function browserTz(): string {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || "America/Los_Angeles";
  } catch {
    return "America/Los_Angeles";
  }
}

const TZ_CHOICES = [
  { tz: "America/Los_Angeles", label: "美西" },
  { tz: "America/Toronto", label: "美东/多伦多" },
  { tz: "Asia/Shanghai", label: "北京" },
];

function fmtDuration(seconds: number): string {
  if (!seconds) return "0";
  if (seconds < 60) return "<1分";
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) return `${minutes}分`;
  const hours = minutes / 60;
  return `${hours >= 10 ? Math.round(hours) : hours.toFixed(1)}小时`;
}

function fmtDay(day: string): string {
  const [, m, d] = day.split("-");
  return `${Number(m)}/${Number(d)}`;
}

function fmtWhen(iso: string | null, tz: string): string {
  if (!iso) return "–";
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return "–";
  try {
    return d.toLocaleString("zh-CN", {
      timeZone: tz, month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit",
    });
  } catch {
    return d.toLocaleString();
  }
}

function calendarDay(iso: string, tz: string): string | null {
  try {
    const parts = new Intl.DateTimeFormat("en-CA", {
      timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit",
    }).formatToParts(new Date(iso));
    const values = Object.fromEntries(parts.map(({ type, value }) => [type, value]));
    return values.year && values.month && values.day ? [values.year, values.month, values.day].join("-") : null;
  } catch {
    return null;
  }
}

// ── Component ────────────────────────────────────────────────────────────────
type DashboardProps = { adminKey: string; backend: string };
type DataSource = "user" | "testing";
type DataSources = { primary: DataSource | null; available: DataSource[] };

export default function UsageDashboard({ adminKey, backend }: DashboardProps) {
  const [sources, setSources] = useState<DataSources | null>();
  const [choice, setChoice] = useState<DataSource | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    setSources(undefined);
    setChoice(null);
    fetch(`${backend}/admin/usage/data-sources`, {
      headers: { "x-admin-key": adminKey }, signal: controller.signal, cache: "no-store",
    }).then(async (response) => {
      const config = response.ok ? await response.json() as DataSources : null;
      if (!controller.signal.aborted) setSources(config && Array.isArray(config.available) ? config : null);
    }).catch(() => {
      // Older backends still support the deployment's default dashboard.
      if (!controller.signal.aborted) setSources(null);
    });
    return () => controller.abort();
  }, [adminKey, backend]);

  const source = choice ?? sources?.primary ?? null;
  const readOnly = source !== (sources?.primary ?? null);
  if (sources === undefined) {
    return <ActivityIndicator accessibilityLabel="正在确认看板数据来源" color={MARK} />;
  }

  return (
    <View>
      {sources?.primary ? (
        <View style={styles.sourceBar} testID="usage-data-sources">
          <View style={styles.filterRow}>
            <Text style={styles.panelTitle}>数据来源</Text>
            <Chip label="用户库" active={source === "user"} disabled={!sources.available.includes("user")}
              onPress={() => setChoice("user")} />
            <Chip label="测试库" active={source === "testing"} disabled={!sources.available.includes("testing")}
              onPress={() => setChoice("testing")} />
          </View>
          {readOnly ? <Text style={styles.hint}>测试库仅供查看。下方管理设置仍属于当前部署。</Text> : null}
          {sources.primary === "user" && !sources.available.includes("testing") ? (
            <Text style={styles.hint}>测试库连接尚未启用。</Text>
          ) : null}
        </View>
      ) : null}
      <ExecutionTracePanel adminKey={adminKey} backend={backend} source={source} />
      <ContentProductionPanel adminKey={adminKey} backend={backend} source={source} />
      <UsageDashboardData key={source ?? "default"} adminKey={adminKey} backend={backend}
        source={source} readOnly={readOnly} />
    </View>
  );
}

function UsageDashboardData({ adminKey, backend, source, readOnly }: DashboardProps & {
  source: DataSource | null;
  readOnly: boolean;
}) {
  const headers = useMemo<Record<string, string>>(() => {
    const values: Record<string, string> = { "x-admin-key": adminKey };
    if (source) values["x-nuri-dashboard-source"] = source;
    return values;
  }, [adminKey, source]);
  const localTz = useMemo(browserTz, []);
  const [days, setDays] = useState<number>(14);
  const [tz, setTz] = useState<string>(localTz);
  const [includeInternal, setIncludeInternal] = useState(source === "testing");
  const [data, setData] = useState<Overview | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState("");
  const [review, setReview] = useState<{
    userId: string; userName: string; userEmail: string | null; day?: string; tz: string; initialTab: DetailTab;
  } | null>(null);
  const [togglingId, setTogglingId] = useState<string | null>(null);
  const [hourMode, setHourMode] = useState<"turns" | "visits">("turns");

  const load = useCallback(async () => {
    setLoading(true);
    setError("");
    try {
      const res = await fetch(
        `${backend}/admin/usage/overview?days=${days}&tz=${encodeURIComponent(tz)}` +
          `&include_internal=${includeInternal}`,
        { headers },
      );
      if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
      setData(await res.json());
    } catch (e: any) {
      setError(`看板加载失败：${String(e?.message || e).slice(0, 200)}`);
    } finally {
      setLoading(false);
    }
  }, [headers, backend, days, tz, includeInternal]);

  useEffect(() => {
    load();
  }, [load]);

  // Quota history reads the largest table over a longer window, so it loads
  // on its own and never holds up the rest of the dashboard.
  const [quotaDays, setQuotaDays] = useState<number>(60);
  const [quota, setQuota] = useState<QuotaReport | null>(null);
  const [quotaError, setQuotaError] = useState("");
  const loadQuota = useCallback(async () => {
    setQuotaError("");
    try {
      const res = await fetch(`${backend}/admin/usage/quota?days=${quotaDays}`, {
        headers,
      });
      if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
      setQuota(await res.json());
    } catch (e: any) {
      setQuota(null);
      setQuotaError(`额度记录加载失败：${String(e?.message || e).slice(0, 200)}`);
    }
  }, [headers, backend, quotaDays]);

  useEffect(() => {
    loadQuota();
  }, [loadQuota]);

  // The OpenAI bill comes from OpenAI itself (cached 10 minutes on the
  // server), so it also loads on its own.
  const [costDays, setCostDays] = useState<number>(30);
  const [costs, setCosts] = useState<CostReport | null>(null);
  const [costError, setCostError] = useState("");
  const loadCosts = useCallback(async (refresh = false) => {
    setCostError("");
    try {
      const res = await fetch(`${backend}/admin/usage/costs?days=${costDays}&refresh=${refresh}`, {
        headers,
      });
      if (!res.ok) {
        const text = await res.text();
        let detail = text;
        try {
          detail = JSON.parse(text).detail ?? text;
        } catch {}
        throw new Error(`${res.status} ${detail}`);
      }
      setCosts(await res.json());
    } catch (e: any) {
      setCosts(null);
      setCostError(`账单加载失败：${String(e?.message || e).slice(0, 200)}`);
    }
  }, [headers, backend, costDays]);

  useEffect(() => {
    loadCosts();
  }, [loadCosts]);

  const [feedbackFilter, setFeedbackFilter] = useState<"all" | "like" | "dislike">("all");
  const [feedback, setFeedback] = useState<FeedbackReport | null>(null);
  const [feedbackError, setFeedbackError] = useState("");
  const loadFeedback = useCallback(async () => {
    setFeedbackError("");
    try {
      const filter = feedbackFilter === "all" ? "" : `&rating=${feedbackFilter}`;
      const res = await fetch(`${backend}/admin/chat-feedback?days=${days}&limit=100${filter}`, {
        headers,
      });
      if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
      setFeedback(await res.json());
    } catch (e: any) {
      setFeedback(null);
      setFeedbackError(`回答反馈加载失败：${String(e?.message || e).slice(0, 200)}`);
    }
  }, [headers, backend, days, feedbackFilter]);

  useEffect(() => { loadFeedback(); }, [loadFeedback]);

  const toggleInternal = async (user: UsageUser) => {
    setTogglingId(user.id);
    try {
      const res = await fetch(`${backend}/admin/accounts/${user.id}`, {
        method: "PATCH",
        headers: { ...headers, "Content-Type": "application/json" },
        body: JSON.stringify({ is_internal: !user.is_internal }),
      });
      if (!res.ok) throw new Error(await res.text());
      await load();
    } catch (e: any) {
      setError(`标记失败：${String(e?.message || e).slice(0, 200)}`);
    } finally {
      setTogglingId(null);
    }
  };

  const tzChoices = useMemo(() => {
    const known = TZ_CHOICES.some((c) => c.tz === localTz);
    return known ? TZ_CHOICES : [{ tz: localTz, label: `本地 (${localTz})` }, ...TZ_CHOICES];
  }, [localTz]);

  const today = data?.daily[data.daily.length - 1];
  const featureUsage = useMemo(() => collectFeatureUsage(data?.users ?? []), [data?.users]);
  const reviewUser = review && data?.users.find((user) => user.id === review.userId);

  function openUser(user: { id: string; nickname: string; email: string | null }, initialTab: DetailTab, day?: string) {
    setReview({
      userId: user.id, userName: user.nickname || user.email || "用户", userEmail: user.email,
      day, tz: data?.tz ?? tz, initialTab,
    });
  }

  return (
    <View style={styles.wrap} testID="usage-dashboard">
      <View style={styles.titleRow}>
        <Text style={styles.title}>用户行为看板</Text>
        {loading ? <ActivityIndicator color={MARK} size="small" /> : null}
      </View>

      {/* Filters: one row above everything they affect. */}
      <View style={styles.filterRow}>
        {WINDOWS.map((d) => (
          <Chip key={d} label={`最近 ${d} 天`} active={days === d} onPress={() => setDays(d)} />
        ))}
        <View style={styles.filterGap} />
        {tzChoices.map((c) => (
          <Chip key={c.tz} label={c.label} active={tz === c.tz} onPress={() => setTz(c.tz)} />
        ))}
        <View style={styles.filterGap} />
        <Chip
          label="含内部账号"
          active={includeInternal}
          onPress={() => setIncludeInternal((v) => !v)}
        />
        <Pressable
          onPress={() => {
            load();
            loadQuota();
            loadCosts(true);
            loadFeedback();
          }}
          style={styles.refreshBtn}
          testID="usage-refresh"
        >
          <Text style={styles.refreshText}>刷新</Text>
        </Pressable>
      </View>

      {error ? <Text style={styles.errorText}>{error}</Text> : null}

      {data && today ? (
        <>
          {!data.visits_available ? (
            <Text style={styles.warnText}>
              user_visits 表还没建：在线时长和访问次数为空。先在 Supabase 跑
              20260910020000_usage_dashboard.sql。
            </Text>
          ) : null}
          {data.truncated.length ? (
            <Text style={styles.warnText}>
              数据量超过读取上限（{data.truncated.join("、")}），下面的数字只覆盖一部分。
            </Text>
          ) : null}

          {/* ── Headline numbers ── */}
          <View style={styles.tileRow}>
            <Tile
              label="测试人数"
              value={String(data.testers.total)}
              hint={`近 ${days} 天新增 ${data.testers.new_in_window}${
                data.testers.unverified ? ` · 未验证 ${data.testers.unverified}` : ""
              }`}
            />
            <Tile
              label="今日活跃"
              value={String(data.testers.active_today)}
              hint={`其中 ${data.testers.chatted_today} 人对话`}
            />
            <Tile
              label={`近 ${days} 天活跃`}
              value={`${data.testers.active_in_window}/${data.testers.total}`}
              hint={
                data.testers.total
                  ? `${Math.round((data.testers.active_in_window / data.testers.total) * 100)}% 回来过`
                  : undefined
              }
            />
            <Tile label="今日对话轮数" value={String(today.turns)} />
            <Tile
              label="今日在线"
              value={fmtDuration(today.online_seconds)}
              hint={
                today.active_users
                  ? `人均 ${fmtDuration(Math.round(today.online_seconds / today.active_users))} · ${today.visits} 次访问`
                  : undefined
              }
            />
          </View>

          {/* ── Daily trend: small multiples, one measure each, never two axes ── */}
          <View style={styles.multiples}>
            <ColumnChart
              title="每日活跃人数"
              values={data.daily.map((d) => d.active_users)}
              labels={data.days}
              format={(v) => `${v} 人`}
              detail={(i) =>
                `${data.daily[i].chatting_users} 人对话${
                  data.daily[i].new_users ? ` · 新增 ${data.daily[i].new_users}` : ""
                }`
              }
            />
            <ColumnChart
              title="每日对话轮数"
              values={data.daily.map((d) => d.turns)}
              labels={data.days}
              format={(v) => `${v} 轮`}
            />
            <ColumnChart
              title="每日在线时长"
              values={data.daily.map((d) => Math.round(d.online_seconds / 60))}
              labels={data.days}
              format={(v) => `${v} 分钟`}
              detail={(i) => `${data.daily[i].visits} 次访问`}
            />
          </View>

          <RegistrationsSection data={data} onPush={(user) => openUser(user, "push")} />
          <FeatureUsageSection active={data.testers.active_in_window} usage={featureUsage} testing={source === "testing"} />

          {/* ── Per-tester matrix ── */}
          <Text style={styles.sectionTitle}>每位测试者 · 每天</Text>
          <Text style={styles.hint}>
            点击用户名查看详情，点“查看推送”查看历史。点击日期格子可查看当天活动、问答和推送。
          </Text>
          <Legend />
          <Matrix
            data={data}
            onSelectDay={(user, day) => openUser(user, "usage", day)}
            onToggleInternal={readOnly ? undefined : toggleInternal}
            onOpenUser={(user) => openUser(user, "usage")}
            onReview={(user, day) => openUser(user, "conversation", day)}
            onPush={(user) => openUser(user, "push")}
            togglingId={togglingId}
          />

          <PushActivity data={data} />

          {/* ── The daily card: built, opened, used ── */}
          <View style={styles.panelBlock} testID="usage-daily-posts">
            <Text style={styles.panelTitle}>每日家长经验卡片（近 {days} 天）</Text>
            <DailyPostsSection posts={data.daily_posts} tz={data.tz} />
          </View>

          {/* ── What the daily cards and chat spend on Tavily ── */}
          {data.search_usage ? (
            <View style={styles.panelBlock} testID="usage-search-usage">
              <Text style={styles.panelTitle}>按账号的 Tavily 搜索用量（近 {days} 天）</Text>
              <Text style={styles.hint}>
                包含所有账号。这是按卡片和聊天记录估算的下限：换搜索方向和重试没有记录，实际会多一些。被 Tavily 拒绝的不计入。
              </Text>
              <SearchUsageTable usage={data.search_usage} />
            </View>
          ) : null}

          {/* ── What they talk about / when ── */}
          <View style={styles.multiples}>
            <View style={[styles.panel, { flexGrow: 2 }]}>
              <Text style={styles.panelTitle}>
                内容分布（{data.topics.labelled_turns} 轮有话题标签
                {data.topics.unlabelled_turns ? `，${data.topics.unlabelled_turns} 轮没有` : ""}）
              </Text>
              <TopicBars categories={data.topics.categories} />
              {data.topics.top.length ? (
                <>
                  <Text style={[styles.panelTitle, { marginTop: spacing.md }]}>最常见的具体话题</Text>
                  <View style={styles.topicWrap}>
                    {data.topics.top.slice(0, 8).map((t) => (
                      <View key={t.topic} style={styles.topicChip}>
                        <Text style={styles.topicText} numberOfLines={1}>
                          {t.topic}
                        </Text>
                        <Text style={styles.topicCount}>{t.turns}</Text>
                      </View>
                    ))}
                  </View>
                </>
              ) : null}
            </View>
            <View style={[styles.panel, { flexGrow: 1 }]}>
              <View style={styles.panelHead}>
                <Text style={styles.panelTitle}>一天里什么时候用</Text>
                <View style={styles.segment}>
                  <Chip small label="对话" active={hourMode === "turns"} onPress={() => setHourMode("turns")} />
                  <Chip small label="上线" active={hourMode === "visits"} onPress={() => setHourMode("visits")} />
                </View>
              </View>
              <ColumnChart
                bare
                peakByDefault
                values={data.hours[hourMode]}
                labels={Array.from({ length: 24 }, (_, h) => `${h}`)}
                format={(v) => (hourMode === "turns" ? `${v} 轮` : `${v} 次上线`)}
                labelFor={(h) => `${h}:00–${h}:59`}
              />
            </View>
          </View>

          <View style={styles.panelBlock} testID="usage-chat-feedback">
            <View style={styles.panelHead}>
              <Text style={styles.panelTitle}>NURI 回答反馈（近 {days} 天）</Text>
              <View style={styles.segment}>
                <Chip small label="全部" active={feedbackFilter === "all"} onPress={() => setFeedbackFilter("all")} />
                <Chip small label="Like" active={feedbackFilter === "like"} onPress={() => setFeedbackFilter("like")} />
                <Chip small label="Dislike" active={feedbackFilter === "dislike"} onPress={() => setFeedbackFilter("dislike")} />
              </View>
            </View>
            {feedbackError ? <Text style={styles.errorText}>{feedbackError}</Text> : null}
            {feedback ? <FeedbackSection report={feedback} tz={data.tz} /> : !feedbackError ? (
              <ActivityIndicator color={MARK} style={{ marginVertical: spacing.sm }} />
            ) : null}
          </View>

          {!readOnly ? <CommunityReportsPanel backend={backend} adminKey={adminKey} /> : null}

          {/* ── OpenAI bill: what the whole organization was charged ── */}
          <View style={styles.panelBlock} testID="usage-openai-costs">
            <View style={styles.panelHead}>
              <Text style={styles.panelTitle}>OpenAI 真实账单（整个组织）</Text>
              <View style={styles.segment}>
                {[7, 30, 90].map((d) => (
                  <Chip key={d} small label={`${d} 天`} active={costDays === d} onPress={() => setCostDays(d)} />
                ))}
              </View>
            </View>
            {costError ? <Text style={styles.errorText}>{costError}</Text> : null}
            {costs ? (
              <CostSection report={costs} />
            ) : !costError ? (
              <ActivityIndicator color={MARK} style={{ marginVertical: spacing.sm }} />
            ) : null}
          </View>

          {/* ── OpenAI quota: how far one top-up goes, and who spends it ── */}
          <Collapsible
            title="OpenAI 额度耗光记录"
            summary={
              quota
                ? quota.current
                  ? `近 ${quota.days} 天耗光 ${quota.incidents.length} 次`
                  : "现在是耗光状态"
                : quotaError
                  ? "加载失败"
                  : "加载中…"
            }
            right={[30, 60, 180].map((d) => (
              <Chip key={d} small label={`${d} 天`} active={quotaDays === d} onPress={() => setQuotaDays(d)} />
            ))}
          >
            {quotaError ? <Text style={styles.errorText}>{quotaError}</Text> : null}
            {quota ? (
              <QuotaSection report={quota} tz={data.tz} />
            ) : !quotaError ? (
              <ActivityIndicator color={MARK} style={{ marginVertical: spacing.sm }} />
            ) : null}
          </Collapsible>

          <Note>
            时区 {data.tz}。对话轮数 = 家长发出的消息数，历史数据完整；在线时长与访问次数来自 App
            心跳，{data.tracking_since ? `从 ${fmtWhen(data.tracking_since, data.tz)} 开始记录` : "还没有记录"}
            ，之前的日子只有对话。测试人数不含内部账号和未验证邮箱的账号。话题分类是关键词归类，适合看比例，不适合逐条核对。
          </Note>
        </>
      ) : !error && loading ? (
        <ActivityIndicator color={MARK} style={{ marginVertical: spacing.lg }} />
      ) : null}
      {review && data ? (
        <UserDetailDashboard
          key={review.userId + ":" + (review.day ?? "all") + ":" + review.tz + ":" + review.initialTab}
          {...review}
          usage={<UserFeatureUsage userId={review.userId} user={reviewUser || undefined} days={data.days}
            day={review.day} testing={source === "testing"} backend={backend} headers={headers} timezone={review.tz} />}
          headers={headers}
          backend={backend}
          formatTime={(timestamp) => fmtWhen(timestamp, review.tz)}
          onClose={() => setReview(null)}
        />
      ) : null}
    </View>
  );
}

// ── Pieces ───────────────────────────────────────────────────────────────────

function Chip({
  label, active, onPress, small, disabled,
}: { label: string; active: boolean; onPress: () => void; small?: boolean; disabled?: boolean }) {
  return (
    <Pressable
      onPress={onPress}
      disabled={disabled}
      style={[styles.chip, small && styles.chipSmall, active && styles.chipActive, disabled && { opacity: 0.5 }]}
      accessibilityRole="button"
      accessibilityState={{ selected: active, disabled }}
    >
      <Text style={[styles.chipText, active && styles.chipTextActive]}>{label}</Text>
    </Pressable>
  );
}

function Tile({
  label, value, hint, alert,
}: { label: string; value: string; hint?: string; alert?: boolean }) {
  return (
    <View style={styles.tile}>
      <Text style={[styles.tileValue, alert && styles.tileValueAlert]}>{value}</Text>
      <Text style={styles.tileLabel}>{label}</Text>
      {hint ? <Text style={styles.tileHint}>{hint}</Text> : null}
    </View>
  );
}

function FeedbackSection({ report, tz }: { report: FeedbackReport; tz: string }) {
  return (
    <View>
      <View style={styles.tileRow}>
        <Tile label="反馈总数" value={String(report.totals.all)} />
        <Tile label="喜欢" value={String(report.totals.like)} />
        <Tile label="不喜欢" value={String(report.totals.dislike)} />
        <Tile label="可进入人工训练审核" value={String(report.totals.training_eligible)} />
      </View>
      {!report.rows.length ? <Text style={styles.hint}>当前筛选下还没有反馈。</Text> : null}
      {report.rows.map((row) => (
        <View key={row.id} style={styles.feedbackRow}>
          <View style={styles.feedbackMetaRow}>
            <Text style={[styles.feedbackBadge, row.rating === "dislike" && styles.feedbackBadgeNegative]}>
              {row.rating === "like" ? "♥ Like" : "☟ Dislike"}
            </Text>
            <Text style={styles.postMeta}>{row.user} · {fmtWhen(row.updated_at, tz)}</Text>
            <Text style={styles.postMeta}>
              {row.training_eligible ? "可训练候选 · 待人工审核" : "仅产品反馈 · 未授权训练"}
            </Text>
          </View>
          {row.prompt ? <Text style={styles.feedbackPrompt}>用户：{row.prompt}</Text> : null}
          <Text style={styles.feedbackResponse}>NURI：{row.response}</Text>
        </View>
      ))}
      <Note>
        Like / Dislike 是回答质量标签，不会自动进入模型训练。只有开启历史训练授权的记录才进入候选池，并保持“待人工审核”，防止错误反馈直接污染训练标准。
      </Note>
    </View>
  );
}

const CHART_H = 96;

/** Single-series columns from one baseline. The newest column is labelled;
 *  any other column's value shows on hover (web) or tap. */
function ColumnChart({
  title, values, labels, format, detail, labelFor, bare, peakByDefault, selectedIndex, onSelectIndex,
}: {
  title?: string;
  values: number[];
  labels: string[];
  format: (v: number) => string;
  detail?: (i: number) => string;
  labelFor?: (i: number) => string;
  bare?: boolean;
  /** Caption the tallest column instead of the newest one when nothing is
   *  hovered — for a distribution, where "latest" means nothing. */
  peakByDefault?: boolean;
  selectedIndex?: number;
  onSelectIndex?: (index: number) => void;
}) {
  const [hover, setHover] = useState<number | null>(null);
  const max = Math.max(1, ...values);
  const resting = peakByDefault ? values.indexOf(Math.max(...values)) : values.length - 1;
  const focus = hover !== null && hover < values.length ? hover : selectedIndex;
  const shown = focus ?? resting;
  const every = values.length > 20 ? Math.ceil(values.length / 8) : 1;
  const axisLabel = (i: number) => (labels[i]?.includes("-") ? fmtDay(labels[i]) : labels[i] ?? "");
  const caption = `${focus === undefined && peakByDefault ? "高峰 " : ""}${
    labelFor ? labelFor(shown) : axisLabel(shown)
  }：${format(values[shown] ?? 0)}${detail ? ` · ${detail(shown)}` : ""}`;

  const body = (
    <>
      {title ? <Text style={styles.panelTitle}>{title}</Text> : null}
      <Text style={styles.chartCaption} numberOfLines={1}>
        {caption}
      </Text>
      <View style={styles.plot}>
        {values.map((v, i) => {
          const h = v ? Math.max(3, Math.round((v / max) * CHART_H)) : 0;
          return (
            <Pressable
              key={i}
              style={styles.slot}
              onHoverIn={() => setHover(i)}
              onHoverOut={() => setHover(null)}
              onPress={() => {
                if (onSelectIndex) onSelectIndex(i);
                else setHover((cur) => (cur === i ? null : i));
              }}
              accessibilityRole="button"
              accessibilityState={onSelectIndex ? { selected: selectedIndex === i } : undefined}
              accessibilityLabel={`${labelFor ? labelFor(i) : axisLabel(i)} ${format(v)}`}
            >
              <View
                style={[
                  styles.column,
                  { height: h, backgroundColor: MARK, opacity: focus === undefined || focus === i ? 1 : 0.45 },
                ]}
              />
            </Pressable>
          );
        })}
      </View>
      {values.length > 10 ? (
        <View style={styles.axis}>
          <Text style={[styles.axisTick, { textAlign: "left" }]}>{axisLabel(0)}</Text>
          <Text style={[styles.axisTick, { textAlign: "center" }]}>{axisLabel(Math.floor((values.length - 1) / 2))}</Text>
          <Text style={[styles.axisTick, { textAlign: "right" }]}>{axisLabel(values.length - 1)}</Text>
        </View>
      ) : (
        <View style={styles.axis}>
          {values.map((_, i) => (
            <Text key={i} style={styles.axisText} numberOfLines={1}>
              {i % every === (values.length - 1) % every ? axisLabel(i) : ""}
            </Text>
          ))}
        </View>
      )}
    </>
  );
  return bare ? <View>{body}</View> : <View style={styles.panel}>{body}</View>;
}

type FeatureUsageRow = { key: string; label: string; count: number; detail?: string; children?: FeatureUsageRow[] };
type FeatureUsage = Map<string, {
  metric: Metric;
  users: Map<string, { count: number; days: Set<string> }>;
}>;

function collectFeatureUsage(users: UsageUser[]): FeatureUsage {
  const result: FeatureUsage = new Map();
  for (const user of users) {
    for (const [day, cell] of Object.entries(user.by_day)) {
      for (const [feature, actions] of Object.entries(cell.features ?? {})) {
        for (const [action, count] of Object.entries(actions)) {
          const metric = metricFor(feature, action);
          if (!metric || !count) continue;
          const key = metric.key + (metric.alpha ? "-alpha" : "");
          const metricUsage = result.get(key) ?? { metric, users: new Map() };
          result.set(key, metricUsage);
          const account = metricUsage.users.get(user.id) ?? { count: 0, days: new Set<string>() };
          account.count += count;
          account.days.add(day);
          metricUsage.users.set(user.id, account);
        }
      }
    }
  }
  return result;
}

type AccountUsage = Map<string, { count: number; days: Set<string> }>;

function mergeAccountUsage(target: AccountUsage, source: AccountUsage) {
  for (const [id, usage] of source) {
    const account = target.get(id) ?? { count: 0, days: new Set<string>() };
    account.count += usage.count;
    usage.days.forEach((day) => account.days.add(day));
    target.set(id, account);
  }
}

function FeatureUsageTree({ usage, group, active, userId, testID }: {
  usage: FeatureUsage; group: FeatureGroup; active?: number; userId?: string; testID: string;
}) {
  const [expanded, setExpanded] = useState<Set<string>>(() => new Set(["total"]));
  const byModule = new Map<Metric["module"], Map<string, { metric: Metric; users: AccountUsage }>>();
  for (const { metric, users } of [...knownMetrics.map((metric) => ({ metric, users: new Map() })), ...usage.values()]) {
    if (!includesMetric(metric, group)) continue;
    const leaves = byModule.get(metric.module) ?? new Map<string, { metric: Metric; users: AccountUsage }>();
    byModule.set(metric.module, leaves);
    const leaf = leaves.get(metric.key) ?? { metric, users: new Map() };
    mergeAccountUsage(leaf.users, users);
    leaves.set(metric.key, leaf);
  }
  const buildRow = (key: string, label: string, accounts: AccountUsage): FeatureUsageRow => {
    if (userId) {
      const account = accounts.get(userId);
      return { key, label, count: account?.count ?? 0, detail: account ? account.days.size + " 天" : undefined };
    }
    const count = [...accounts.values()].reduce((total, row) => total + row.count, 0);
    const share = active ? pct(accounts.size, active) : "—";
    const detail = accounts.size
      ? accounts.size + "/" + active + " 人（" + share + "） · 使用者人均 " + (count / accounts.size).toFixed(1) + " 次"
      : undefined;
    return { key, label, count, detail };
  };
  const total: AccountUsage = new Map();
  const branchKeys: string[] = [];
  type UsageSubgroup = { users: AccountUsage; rows: FeatureUsageRow[] };
  const modules = [...byModule].map(([key, leaves]): FeatureUsageRow => {
    const moduleKey = "module-" + key;
    const combined: AccountUsage = new Map();
    const children: FeatureUsageRow[] = [];
    const subgroups = new Map<NonNullable<Metric["subgroup"]>, UsageSubgroup>();

    branchKeys.push(moduleKey);
    for (const { metric, users } of leaves.values()) {
      mergeAccountUsage(combined, users);
      const row = buildRow(metric.key, metric.label, users);
      if (metric.subgroup) {
        const subgroup: UsageSubgroup = subgroups.get(metric.subgroup) ?? { users: new Map(), rows: [] };
        mergeAccountUsage(subgroup.users, users);
        subgroup.rows.push(row);
        subgroups.set(metric.subgroup, subgroup);
      } else {
        children.push(row);
      }
    }
    for (const [subgroupName, subgroup] of subgroups) {
      const subgroupKey = moduleKey + "-" + subgroupName;
      branchKeys.push(subgroupKey);
      children.push({ ...buildRow(subgroupKey, SUBGROUP_LABELS[subgroupName], subgroup.users), children: subgroup.rows });
    }
    mergeAccountUsage(total, combined);
    return { ...buildRow(moduleKey, MODULE_LABELS[key], combined), children };
  });
  const allExpanded = expanded.has("total") && branchKeys.every((key) => expanded.has(key));
  const toggleRow = (key: string) => setExpanded((current) => {
    const next = new Set(current);
    if (next.has(key)) next.delete(key);
    else next.add(key);
    return next;
  });
  const toggleAll = () => setExpanded(new Set(allExpanded ? ["total"] : ["total", ...branchKeys]));

  return (
    <View style={styles.featureChart} testID={testID}>
      <View style={styles.featureTreeTools}>
        <Chip small label={allExpanded ? "收起全部" : "展开全部"} active={false} onPress={toggleAll} />
      </View>
      <FeatureUsageRows rows={[{ ...buildRow("total", "行为合计", total), children: modules }]}
        expanded={expanded} onToggle={toggleRow} root />
    </View>
  );
}

function FeatureGroupControls({ active, onChange }: { active: FeatureGroup; onChange: (group: FeatureGroup) => void }) {
  return <View style={styles.featureControlGroup}>
    {([["regular", "常规功能"], ["alpha", "Alpha 实验功能"], ["all", "全部功能"]] as const).map(([key, label]) => (
      <Chip key={key} small label={label} active={active === key} onPress={() => onChange(key)} />
    ))}
  </View>;
}

function FeatureUsageRows({ rows, expanded, onToggle, root = false }: {
  rows: FeatureUsageRow[]; expanded: Set<string>; onToggle: (key: string) => void; root?: boolean;
}) {
  const ranked = [...rows].sort((a, b) => b.count - a.count);
  const max = ranked[0]?.count ?? 0;
  return ranked.map((row) => {
    const open = expanded.has(row.key);
    const rowId = "feature-usage-row-" + row.key;
    const rowStyle = [styles.featureChartRow, row.children && styles.featureTreeBranch, root && styles.featureTreeRoot];
    const content = <>
      <View style={styles.featureChartHeading}>
        <View style={styles.featureTreeLabel}>
          {row.children ? (
            <Ionicons name={open ? "chevron-down" : "chevron-forward"} size={15} color={INK_SECONDARY}
              aria-hidden accessibilityElementsHidden importantForAccessibility="no" />
          ) : null}
          <Text style={[styles.featureChartLabel, root && styles.detailTitle]}>{row.label}</Text>
        </View>
        <Text style={row.count ? styles.featureChartValue : styles.featureChartTick}>
          {row.count ? row.count + " 次" : "暂无记录"}
        </Text>
      </View>
      {row.detail ? <Text style={styles.featureChartDetail}>{row.detail}</Text> : null}
      {!root && row.count > 0 ? (
        <View style={styles.featureChartTrack} accessibilityElementsHidden importantForAccessibility="no-hide-descendants">
          <View testID={"feature-usage-bar-" + row.key}
            style={[styles.featureChartFill, { width: ((row.count / max * 100) + "%") as `${number}%` }]} />
        </View>
      ) : null}
    </>;
    return (
      <View key={row.key}>
        {row.children ? <>
          <Pressable accessibilityRole="button" aria-expanded={open} accessibilityState={{ expanded: open }}
            onPress={() => onToggle(row.key)} style={rowStyle} testID={rowId}>
            {content}
          </Pressable>
          {open ? (
            <View style={styles.featureTreeChildren} testID={"feature-usage-children-" + row.key}>
              <FeatureUsageRows rows={row.children} expanded={expanded} onToggle={onToggle} />
            </View>
          ) : null}
        </> : <View style={rowStyle} testID={rowId}>{content}</View>}
      </View>
    );
  });
}

function FeatureUsageSection({ active, usage, testing }: {
  active: number;
  usage: FeatureUsage;
  testing: boolean;
}) {
  const [group, setGroup] = useState<FeatureGroup>("all");
  return (
    <View style={styles.panelBlock} testID="usage-feature-frequencies">
      <View style={styles.featureControls}>
        <Text style={styles.detailTitle} accessibilityRole="header">功能用量总览</Text>
        {testing ? <FeatureGroupControls active={group} onChange={setGroup} /> : null}
      </View>
      <Text style={styles.hint}>模块人数按账号去重，使用率按所选期间 {active} 个活跃账号计算。</Text>
      <FeatureUsageTree usage={usage} group={group} active={active} testID="usage-feature-comparison" />
      <Text style={styles.hint}>次数按记录的动作统计。查看摘要和点击原文分别计数。</Text>
    </View>
  );
}

type ActivityEvent = { feature: string; action: string; occurred_at: string; target_id?: string; platform?: string };
type ActivityProps = { backend: string; headers: Record<string, string>; userId: string; timezone: string };
type ActivityResult = { events: ActivityEvent[]; has_more: boolean; next_before?: string | null };

function ActivityTimeline({ backend, headers, userId, timezone, startDay, endDay }: ActivityProps & {
  startDay: string; endDay: string;
}) {
  const [result, setResult] = useState<ActivityResult | null>(null);
  const [batch, setBatch] = useState(12);
  const [error, setError] = useState(false);
  const [retry, setRetry] = useState(0);
  const [before, setBefore] = useState<string | undefined>();
  const [loadingOlder, setLoadingOlder] = useState(false);
  useEffect(() => {
    const controller = new AbortController();
    const query = new URLSearchParams({ user_id: userId, start_day: startDay, end_day: endDay, tz: timezone });
    setError(false);
    if (before) query.set("before", before);
    fetch(backend + "/admin/usage/feature-activity?" + query.toString(), {
      headers, signal: controller.signal, cache: "no-store",
    }).then((response) => {
      if (!response.ok) throw new Error("feature-activity");
      return response.json() as Promise<ActivityResult>;
    }).then((rows) => {
      if (!controller.signal.aborted) {
        setResult((previous) => before && previous
          ? { ...rows, events: [...previous.events, ...rows.events] }
          : rows);
        if (before) setBatch((count) => count + 24);
      }
    }).catch(() => {
      if (!controller.signal.aborted) setError(true);
    }).finally(() => {
      if (!controller.signal.aborted) setLoadingOlder(false);
    });
    return () => controller.abort();
  }, [backend, headers, userId, timezone, startDay, endDay, before, retry]);

  if (error) return <View>
    <Text style={styles.hint}>无法读取行为明细。</Text>
    <Chip small label="重试" active={false} onPress={() => setRetry((value) => value + 1)} />
  </View>;
  if (result === null) return <ActivityIndicator color={MARK} />;
  const targetNumbers = new Map<string, number>();
  const platformLabels: Record<string, string> = { ios: "iOS", android: "Android", web: "网页" };
  return <View testID="usage-activity-timeline">
    {result.events.length === 0 ? <Text style={styles.hint}>这段时间暂无行为记录。</Text> : null}
    {result.events.slice(0, batch).map((event, index) => {
      const metric = metricFor(event.feature, event.action);
      if (!metric) return null;
      const sharedTarget = (metric.module === "push" || metric.module === "community") && event.target_id;
      if (sharedTarget && !targetNumbers.has(sharedTarget)) targetNumbers.set(sharedTarget, targetNumbers.size + 1);
      return <View key={index} style={styles.featureChartRow}>
        <Text style={styles.featureChartLabel}>{metric.label}</Text>
        <Text style={styles.hint}>{fmtWhen(event.occurred_at, timezone)}
          {event.platform && platformLabels[event.platform] ? " · " + platformLabels[event.platform] : ""}
          {sharedTarget ? " · 对象 #" + targetNumbers.get(sharedTarget) : ""}
        </Text>
      </View>;
    })}
    {batch < result.events.length
      ? <Chip small label="显示更多行为" active={false} onPress={() => setBatch((count) => count + 24)} />
      : result.next_before && !loadingOlder ? <Chip small label="加载更早行为" active={false} onPress={() => {
        setLoadingOlder(true);
        setBefore(result.next_before ?? undefined);
      }} /> : loadingOlder ? <ActivityIndicator color={MARK} /> : null}
  </View>;
}

function UserFeatureUsage({ userId, user, days, day, testing, backend, headers, timezone }: ActivityProps & {
  user?: UsageUser;
  days: string[];
  day?: string;
  testing: boolean;
}) {
  const [group, setGroup] = useState<FeatureGroup>("all");
  const [focusDay, setFocusDay] = useState(day);
  const cell = focusDay ? user?.by_day[focusDay] : undefined;
  const scopedUsage = useMemo(() => collectFeatureUsage(user
    ? [focusDay ? { ...user, by_day: cell ? { [focusDay]: cell } : {} } : user] : []), [user, focusDay, cell]);
  const startDay = focusDay ?? days[0];
  const endDay = focusDay ?? days[days.length - 1];
  return (
    <View>
      <View style={styles.featureControls}>
        <View style={styles.featureControlGroup}>
          <Text style={styles.hint}>{focusDay ?? startDay + " 至 " + endDay}</Text>
          {focusDay ? <Chip small label="查看整个统计期间" active={false} onPress={() => setFocusDay(undefined)} /> : null}
        </View>
        {testing ? <FeatureGroupControls active={group} onChange={setGroup} /> : null}
      </View>
      {focusDay ? (
        <Text style={styles.hint}>
          对话 {cell?.turns ?? 0} 轮 · 访问 {cell?.visits ?? 0} 次 · 在线 {fmtDuration(cell?.online_seconds ?? 0)}
        </Text>
      ) : null}
      <Collapsible title="具体行为记录" summary="按时间倒序" defaultOpen testID="usage-user-activity">
        <ActivityTimeline key={startDay + endDay} userId={userId} backend={backend} headers={headers}
          timezone={timezone} startDay={startDay} endDay={endDay} />
      </Collapsible>
      <FeatureUsageTree usage={scopedUsage} group={group} userId={userId} testID="usage-feature-accounts" />
    </View>
  );
}

function hasFeatureActivity(features?: DayCell["features"]): boolean {
  return Object.values(features ?? {}).some((actions) => Object.values(actions).some((count) => count > 0));
}

const DETAIL_PAGE_SIZE = 20;

function DetailPager({ page, pages, onPage }: { page: number; pages: number; onPage: (page: number) => void }) {
  if (pages < 2) return null;
  return (
    <View style={styles.detailPager}>
      {page > 0 ? <Chip small label="上一页" active={false} onPress={() => onPage(page - 1)} /> : null}
      <Text style={styles.postMeta}>第 {page + 1} / {pages} 页</Text>
      {page < pages - 1 ? <Chip small label="下一页" active={false} onPress={() => onPage(page + 1)} /> : null}
    </View>
  );
}

type RegistrationPush = { onPush: (user: RegistrationDay["users"][number]) => void };

function RegistrationsSection({ data, onPush }: { data: Overview } & RegistrationPush) {
  const [selectedDay, setSelectedDay] = useState<string | null>(null);
  const rows = data.registrations;
  const counts = new Map(rows?.map((row) => [row.day, row.users]));
  const activeDay = selectedDay && data.days.includes(selectedDay) ? selectedDay : data.days[data.days.length - 1];
  if (!activeDay) return null;
  const users = counts.get(activeDay) ?? [];
  return (
    <View style={styles.panelBlock} testID="usage-registrations">
      <ColumnChart
        bare
        title="每日新增注册"
        values={data.daily.map((d) => rows ? counts.get(d.day)?.length ?? 0 : d.new_users)}
        labels={data.days}
        format={(v) => `${v} 人`}
        selectedIndex={data.days.indexOf(activeDay)}
        onSelectIndex={(index) => setSelectedDay(data.days[index])}
      />
      <Text style={styles.hint}>
        {rows ? "按账号创建日期统计。点日期查看注册时间与邮箱验证状态。" : "后端暂未提供注册明细；图表只显示已验证账号数。"}
      </Text>
      {rows ? <RegistrationList key={activeDay} day={activeDay} users={users} tz={data.tz} onPush={onPush} /> : null}
    </View>
  );
}

function RegistrationList({ day, users, tz, onPush }: { day: string; users: RegistrationDay["users"]; tz: string } & RegistrationPush) {
  const [page, setPage] = useState(0);
  const pages = Math.ceil(users.length / DETAIL_PAGE_SIZE);
  const visiblePage = Math.max(0, Math.min(page, pages - 1));
  return (
    <View testID="usage-registration-detail">
      <Text style={styles.detailTitle}>{day} · {users.length} 位新增注册</Text>
      {!users.length ? <Text style={styles.detailText}>没有新增注册记录。</Text> : null}
      {users.slice(visiblePage * DETAIL_PAGE_SIZE, (visiblePage + 1) * DETAIL_PAGE_SIZE).map((u) => (
        <View key={u.id} style={styles.postRow}>
          <Text style={styles.name}>{u.nickname || u.email || u.id}</Text>
          {u.nickname && u.email ? <Text selectable style={styles.postMeta}>{u.email}</Text> : null}
          <Text style={styles.detailText}>
            注册时间：{fmtWhen(u.created_at, tz)} · {u.verified ? "邮箱已验证" : "邮箱待验证"}
          </Text>
          <Pressable accessibilityRole="button" style={styles.reviewLink} onPress={() => onPush(u)}
            accessibilityLabel={"查看注册用户推送 " + (u.nickname || u.email)}>
            <Text style={styles.reviewLinkText}>查看推送</Text>
          </Pressable>
        </View>
      ))}
      <DetailPager page={visiblePage} pages={pages} onPage={setPage} />
    </View>
  );
}

const PUSH_DELIVERY_LABELS: Record<PushRow["delivery_status"], string> = {
  accepted: "推送服务已接受",
  partial: "推送服务部分接受",
  rejected: "推送服务拒绝",
  not_attempted: "未记录发送尝试",
};
const PUSH_PLATFORMS: Record<string, string> = {
  ios: "iOS / APNs", android: "Android / FCM", apns: "iOS / APNs", fcm: "Android / FCM",
};
const PUSH_CATEGORIES: Record<string, string> = {
  article: "文章", youtube_video: "YouTube 视频", nearby_activity: "附近活动",
  care: "NURI 关怀", community: "社区", other: "其他",
};

function PushActivity({ data }: { data: Overview }) {
  const [page, setPage] = useState(0);
  const [day, setDay] = useState("all");
  const [category, setCategory] = useState("all");
  const [query, setQuery] = useState("");
  const [showAllStatuses, setShowAllStatuses] = useState(false);
  const rows = data.pushes ?? [];
  const categories = [...new Set(rows.map((row) => row.category))];
  const filteredRows = rows.filter((row) => {
    if (!showAllStatuses && row.delivery_status !== "accepted" && row.delivery_status !== "partial") return false;
    if (day !== "all" && ![
      row.sent_at, row.last_sent_at, row.opened_at, row.system_push_opened_at,
      row.sent_at ? null : row.scheduled_at,
    ].some((when) => when && calendarDay(when, data.tz) === day)) return false;
    if (category !== "all" && row.category !== category) return false;
    const needle = query.trim().toLowerCase();
    return !needle || [row.user, row.email, row.title, row.body].some((value) =>
      (value || "").toLowerCase().includes(needle),
    );
  });
  const pages = Math.ceil(filteredRows.length / DETAIL_PAGE_SIZE);
  const visiblePage = Math.max(0, Math.min(page, pages - 1));
  return (
    <Collapsible
      title="推送通知明细"
      summary={data.pushes_available
        ? `服务商接受 ${rows.filter((row) => row.delivery_status === "accepted" || row.delivery_status === "partial").length} 条`
        : "数据暂不可用"}
      testID="usage-push-activity"
    >
      <Text style={styles.hint}>APNs / FCM 接受推送不等于设备送达。系统推送点击与在 App 通知历史中打开分开记录；未观察到不等于用户没有看过。</Text>
      {!categories.includes("nearby_activity") ? (
        <Text style={styles.hint}>当前未接入附近活动推送；这里不把未接入当成 0 次打开。</Text>
      ) : null}
      {data.push_tracking_since ? (
        <Text style={styles.hint}>本窗口最早的打开记录：{fmtWhen(data.push_tracking_since, data.tz)}。</Text>
      ) : null}
      {data.pushes_available ? (
        <>
          <TextInput
            value={query}
            onChangeText={(value) => { setQuery(value); setPage(0); }}
            placeholder="搜索用户、标题或推送正文"
            accessibilityLabel="搜索推送用户或内容"
            style={styles.pushSearch}
          />
          <ScrollView horizontal showsHorizontalScrollIndicator={false} style={styles.pushFilters}>
            <View style={styles.filterRow}>
              <Chip small label="全部日期" active={day === "all"} onPress={() => { setDay("all"); setPage(0); }} />
              {data.days.slice().reverse().map((value) => (
                <Chip key={value} small label={fmtDay(value)} active={day === value}
                  onPress={() => { setDay(value); setPage(0); }} />
              ))}
            </View>
          </ScrollView>
          <View style={styles.filterRow}>
            <Chip small label="已接受" active={!showAllStatuses}
              onPress={() => { setShowAllStatuses(false); setPage(0); }} />
            <Chip small label="含未发送/失败" active={showAllStatuses}
              onPress={() => { setShowAllStatuses(true); setPage(0); }} />
            <Chip small label="全部类别" active={category === "all"}
              onPress={() => { setCategory("all"); setPage(0); }} />
            {categories.map((value) => (
              <Chip key={value} small label={PUSH_CATEGORIES[value] ?? value} active={category === value}
                onPress={() => { setCategory(value); setPage(0); }} />
            ))}
          </View>
          <Text style={styles.hint}>筛选后 {filteredRows.length} 条；日期筛选包含发送与打开动作，旧推送在新一天被点开时也会出现。</Text>
        </>
      ) : null}
      {!data.pushes_available ? (
        <Text style={styles.detailText}>推送统计来源暂不可用。</Text>
      ) : !filteredRows.length ? (
        <Text style={styles.detailText}>当前筛选条件下没有推送记录。</Text>
      ) : (
        <>
          {filteredRows.slice(visiblePage * DETAIL_PAGE_SIZE, (visiblePage + 1) * DETAIL_PAGE_SIZE).map((row) => {
            const platforms = [...new Set(row.platforms.map((platform) =>
              PUSH_PLATFORMS[platform.toLowerCase()] ?? "平台未知",
            ))].join("、");
            const accepted = row.delivery_status === "accepted" || row.delivery_status === "partial";
            return (
              <View key={row.id} style={styles.postRow} testID="usage-push-row">
                <Text style={styles.detailTitle}>{row.title || "（无标题）"}</Text>
                {row.body ? <Text selectable style={styles.detailText}>{row.body}</Text> : null}
                <Text style={styles.postMeta}>
                  {row.user || row.email || "未知账号"}{row.email && row.email !== row.user ? ` (${row.email})` : ""}
                  {row.category ? ` · ${PUSH_CATEGORIES[row.category] ?? row.category}` : ""}
                </Text>
                <Text style={styles.detailText}>
                  排程：{fmtWhen(row.scheduled_at, data.tz)} · 首次接受时间：{fmtWhen(row.sent_at, data.tz)}
                  {row.last_sent_at && row.last_sent_at !== row.sent_at ? ` · 最近接受：${fmtWhen(row.last_sent_at, data.tz)}` : ""}
                </Text>
                <Text style={styles.detailText}>
                  {PUSH_DELIVERY_LABELS[row.delivery_status] ?? "接收状态未知"}
                  {platforms ? ` · 已接受平台：${platforms}` : accepted ? " · 已接受平台未知" : ""}
                  {row.status ? ` · 任务状态：${row.status}` : ""}
                </Text>
                <Text style={styles.detailText}>
                  {row.system_push_opened_at
                    ? `系统推送点开：${fmtWhen(row.system_push_opened_at, data.tz)}`
                    : "未观察到系统推送点开"}
                  {row.opened_at ? ` · 内容打开：${fmtWhen(row.opened_at, data.tz)}（${row.open_source === "inbox" ? "通知历史" : row.open_source === "system_push" ? "系统推送" : "来源未确认"}）` : " · 未观察到内容打开"}
                </Text>
              </View>
            );
          })}
          <DetailPager page={visiblePage} pages={pages} onPage={setPage} />
        </>
      )}
    </Collapsible>
  );
}

function Legend() {
  return (
    <View style={styles.legendRow}>
      <View style={[styles.legendSwatch, { backgroundColor: PRESENT_ONLY }]} />
      <Text style={styles.legendText}>上线未对话</Text>
      {RAMP_BINS.map((b, i) => (
        <View key={b.label} style={styles.legendItem}>
          <View style={[styles.legendSwatch, { backgroundColor: RAMP[i] }]} />
          <Text style={styles.legendText}>{b.label} 轮</Text>
        </View>
      ))}
    </View>
  );
}

const NAME_W = 190;
const STAT_COLS = [
  { key: "days", label: "活跃天", width: 58 },
  { key: "turns", label: "对话轮", width: 58 },
  { key: "online", label: "在线", width: 66 },
  { key: "visits", label: "访问", width: 48 },
  { key: "last", label: "最近在线", width: 108 },
] as const;
const CELL = 30;

function Matrix({
  data, onSelectDay, onToggleInternal, onOpenUser, onReview, onPush, togglingId,
}: {
  data: Overview;
  onSelectDay: (user: UsageUser, day: string) => void;
  onToggleInternal?: (u: UsageUser) => void;
  onOpenUser: (u: UsageUser) => void;
  onReview: (u: UsageUser, day?: string) => void;
  onPush: (u: UsageUser) => void;
  togglingId: string | null;
}) {
  const [query, setQuery] = useState("");
  if (!data.users.length) {
    return <Text style={styles.hint}>还没有测试者。</Text>;
  }
  const filter = query.trim().toLowerCase();
  const users = data.users.filter((user) => `${user.nickname} ${user.email ?? ""}`.toLowerCase().includes(filter));
  const every = data.days.length > 14 ? 3 : 1;
  return (
    <>
      <TextInput style={styles.featureSearch} accessibilityLabel="搜索用户" placeholder="按昵称或邮箱搜索用户"
        value={query} onChangeText={setQuery} />
      {users.length ? <ScrollView horizontal showsHorizontalScrollIndicator style={styles.matrixScroll}>
      <View>
        <View style={styles.matrixHeader}>
          <Text style={[styles.th, { width: NAME_W }]}>测试者</Text>
          {STAT_COLS.map((c) => (
            <Text key={c.key} style={[styles.th, { width: c.width }]}>
              {c.label}
            </Text>
          ))}
          {data.days.map((d, i) => (
            <Text key={d} style={[styles.th, styles.dayHead]}>
              {i % every === (data.days.length - 1) % every ? fmtDay(d) : ""}
            </Text>
          ))}
          {onToggleInternal ? <Text style={[styles.th, { width: 84, textAlign: "center" }]}>标记</Text> : null}
        </View>
        {users.map((u) => (
          <View key={u.id} style={styles.matrixRow}>
            <View style={{ width: NAME_W }}>
              <Pressable accessibilityRole="button" testID="usage-open-user"
                accessibilityLabel={`查看 ${u.nickname || u.email} 的用户详情`} onPress={() => onOpenUser(u)}>
                <Text style={styles.matrixUserLink} numberOfLines={1}>
                  {u.nickname || u.email}
                  {u.is_internal ? "  · 内部" : ""}
                </Text>
              </Pressable>
              <Text style={styles.email} numberOfLines={1}>
                {u.email}
              </Text>
              <View style={{ flexDirection: "row", gap: 8 }}>
                <Pressable accessibilityRole="button" testID="usage-review-user"
                  accessibilityLabel={"查看问答 " + (u.nickname || u.email)}
                  onPress={() => onReview(u)} style={styles.reviewLink}>
                  <Text style={styles.reviewLinkText}>查看问答</Text>
                </Pressable>
                <Pressable accessibilityRole="button" testID="usage-push-user"
                  accessibilityLabel={"查看推送 " + (u.nickname || u.email)}
                  onPress={() => onPush(u)} style={styles.reviewLink}>
                  <Text style={styles.reviewLinkText}>查看推送</Text>
                </Pressable>
              </View>
            </View>
            <Text style={[styles.td, { width: 58 }]}>
              {u.days_active}/{data.days.length}
            </Text>
            <Text style={[styles.td, { width: 58 }]}>{u.turns}</Text>
            <Text style={[styles.td, { width: 66 }]}>{fmtDuration(u.online_seconds)}</Text>
            <Text style={[styles.td, { width: 48 }]}>{u.visits}</Text>
            <Text style={[styles.td, { width: 108 }]} numberOfLines={1}>
              {fmtWhen(u.last_seen_at, data.tz)}
            </Text>
            {data.days.map((d) => {
              const cell = u.by_day[d];
              const present = !!cell && (cell.turns > 0 || cell.visits > 0);
              const hasFeatures = hasFeatureActivity(cell?.features);
              const bin = cell && cell.turns ? binFor(cell.turns) : -1;
              const fill = bin >= 0 ? RAMP[bin] : present ? PRESENT_ONLY : "transparent";
              return (
                <Pressable
                  key={d}
                  onPress={() => bin >= 0 ? onReview(u, d) : onSelectDay(u, d)}
                  style={styles.cellHit}
                  accessibilityRole="button"
                  accessibilityLabel={`${u.nickname || u.email} ${d} ${present ? `${cell.turns} 轮` : hasFeatures ? "记录到功能动作" : "未观察到活动"}`}
                >
                  <View
                    style={[
                      styles.cell,
                      { backgroundColor: fill },
                      !present && styles.cellEmpty,
                    ]}
                  >
                    {cell && cell.turns ? (
                      <Text style={[styles.cellText, bin >= 3 && { color: "#fff" }]}>{cell.turns}</Text>
                    ) : !present && hasFeatures ? <Text style={styles.cellText}>·</Text> : null}
                  </View>
                </Pressable>
              );
            })}
            {onToggleInternal ? (
              <Pressable
                onPress={() => onToggleInternal(u)}
                disabled={togglingId === u.id}
                style={[styles.flagBtn, togglingId === u.id && { opacity: 0.5 }]}
              >
                <Text style={styles.flagText}>{u.is_internal ? "设为测试者" : "设为内部"}</Text>
              </Pressable>
            ) : null}
          </View>
        ))}
      </View>
      </ScrollView> : <Text style={styles.hint}>没有匹配的账号。</Text>}
    </>
  );
}

function pct(part: number, whole: number): string {
  return whole ? `${Math.round((part / whole) * 100)}%` : "–";
}

function DailyPostsSection({ posts, tz }: { posts: DailyPosts | undefined; tz: string }) {
  const [showAllPosts, setShowAllPosts] = useState(false);
  if (posts === undefined) return null;
  if (posts === null) {
    return (
      <Text style={styles.warnText}>
        daily_post_cards 表还没建：先在 Supabase 跑 20260911010000_daily_post_cards.sql。
      </Text>
    );
  }
  const { totals } = posts;
  const attempted = totals.ready + totals.empty + totals.failed;
  const recent = showAllPosts ? posts.recent : posts.recent.slice(0, 3);
  return (
    <View>
      <View style={styles.tileRow}>
        <Tile
          label="生成成功"
          value={String(totals.ready)}
          hint={attempted ? `共尝试 ${attempted} 次 · 成功率 ${pct(totals.ready, attempted)}` : undefined}
        />
        <Tile label="打开" value={String(totals.opened)} hint={`占生成 ${pct(totals.opened, totals.ready)}`} />
        <Tile
          label="点原帖"
          value={String(totals.source_clicks)}
          hint={`占打开 ${pct(totals.source_clicks, totals.opened)}`}
        />
        <Tile label="去聊天" value={String(totals.chats)} hint={`占打开 ${pct(totals.chats, totals.opened)}`} />
      </View>
      {posts.recent.length ? (
        <>
          <Text style={[styles.panelTitle, { marginTop: spacing.sm }]}>最近发出的卡片（点标题看原帖）</Text>
          {recent.map((row) => (
            <View key={`${row.day}:${row.email}`} style={styles.postRow}>
              <Text style={styles.postMeta} numberOfLines={1}>
                {row.day.slice(5).replace("-", "/")} · {row.user}
                {"  "}
                {row.basis === "conversation" ? "按对话" : "按月龄"}
                {row.author_kind === "parent_group_answers" ? " · 家长群讨论" : " · 家长分享"}
                {row.has_excerpt ? "" : " · 无原文摘录"}
              </Text>
              <Pressable
                onPress={() => /^https:\/\//i.test(row.source_url) && void Linking.openURL(row.source_url)}
                accessibilityRole="link"
              >
                <Text style={styles.postTitle} numberOfLines={2}>{row.headline}</Text>
              </Pressable>
              <Text style={styles.postMeta} numberOfLines={1}>
                {row.source_label}
                {"   "}
                {[row.opened ? "已打开" : "未打开", row.source_clicked ? "点了原帖" : "", row.chat ? "去聊天了" : ""]
                  .filter(Boolean)
                  .join(" · ")}
              </Text>
            </View>
          ))}
          {posts.recent.length > 3 ? (
            <Pressable onPress={() => setShowAllPosts((v) => !v)} hitSlop={6}>
              <Text style={styles.moreLink}>
                {showAllPosts ? "只看最近 3 张" : `查看全部 ${posts.recent.length} 张`}
              </Text>
            </Pressable>
          ) : null}
        </>
      ) : (
        <Text style={styles.hint}>这个范围内还没有发出的卡片。</Text>
      )}
      <Note>
        {`按对话找到 ${posts.basis.conversation || 0} 张 · 按孩子月龄找到 ${posts.basis.profile || 0} 张`}
        {totals.empty ? ` · ${totals.empty} 次当天没找到合适的帖子` : ""}
        {totals.failed ? ` · ${totals.failed} 次出错` : ""}
        。按对话找需要家长打开“外部内容检索”开关。卡片的日期是测试者自己时区的“当天”，不随上面选的时区（{tz}）变。
      </Note>
    </View>
  );
}

function SearchUsageTable({ usage }: { usage: NonNullable<SearchUsage> }) {
  if (!usage.accounts.length) {
    return <Text style={styles.hint}>这段时间没有记录到搜索。</Text>;
  }
  const row = (key: string, name: string, counts: SearchCounts, bold = false) => (
    <View key={key} style={styles.matrixRow}>
      <Text style={[styles.td, styles.searchName, bold && styles.searchBold]} numberOfLines={1}>
        {name}
      </Text>
      {([counts.posts, counts.videos, counts.chats, counts.total] as const).map((value, i) => (
        <Text key={i} style={[styles.td, styles.searchCount, (bold || i === 3) && styles.searchBold]}>
          {value}
        </Text>
      ))}
    </View>
  );
  return (
    <View>
      <View style={styles.matrixHeader}>
        <Text style={[styles.th, styles.searchName]}>账号</Text>
        {["帖子", "视频", "聊天", "合计"].map((label) => (
          <Text key={label} style={[styles.th, styles.searchCount]}>
            {label}
          </Text>
        ))}
      </View>
      {usage.accounts.map((a) =>
        row(a.id, `${a.email || a.nickname || a.id}${a.is_test ? "（测试账号）" : ""}`, a),
      )}
      {row("totals", "合计", usage.totals, true)}
    </View>
  );
}

function SpendBar({ split }: { split: SpendSplit[] }) {
  const parts = split.filter((s) => s.tokens > 0);
  if (!parts.length) return <Text style={styles.hint}>这段时间没有 token 记录。</Text>;
  return (
    <View>
      {/* 100% stacked: segments separated by 2px of surface. */}
      <View style={styles.spendTrack}>
        {parts.map((s) => (
          <View
            key={s.key}
            style={{ flex: s.tokens, backgroundColor: SPEND_COLORS[s.key], height: 12 }}
            accessibilityLabel={`${s.label} ${Math.round(s.share * 100)}%`}
          />
        ))}
      </View>
      <View style={styles.spendLegend}>
        {split.map((s) => (
          <View key={s.key} style={styles.legendItem}>
            <View style={[styles.legendSwatch, { backgroundColor: SPEND_COLORS[s.key] }]} />
            <Text style={styles.legendText}>
              {s.label} {Math.round(s.share * 100)}% · {fmtTokens(s.tokens)}
            </Text>
          </View>
        ))}
      </View>
    </View>
  );
}

function fmtUsd(v: number): string {
  if (v > 0 && v < 0.01) return `$${v.toFixed(4)}`;
  return `$${v.toFixed(2)}`;
}

function CostBars({ rows }: { rows: { key: string; name: string; usd: number; share: number }[] }) {
  if (!rows.length) return <Text style={styles.hint}>这段时间没有花费。</Text>;
  const max = Math.max(...rows.map((r) => r.usd), 0.0001);
  return (
    <View>
      {rows.map((r) => (
        <View key={r.key} style={styles.hbarRow}>
          <Text style={styles.costLabel} numberOfLines={1}>
            {r.name}
          </Text>
          <View style={styles.hbarTrack}>
            <View style={[styles.hbar, { width: `${Math.max(2, (r.usd / max) * 100)}%` }]} />
          </View>
          <Text style={styles.costValue}>
            {fmtUsd(r.usd)} · {Math.round(r.share * 100)}%
          </Text>
        </View>
      ))}
    </View>
  );
}

function CostSection({ report }: { report: CostReport }) {
  if (!report.configured) {
    return (
      <Text style={styles.hint}>
        还没有配置 OPENAI_ADMIN_KEY：在 Vercel 环境变量里加上（Production 和 Preview），重新部署后这里会显示真实账单。
      </Text>
    );
  }
  const perTurn = report.usd_per_turn;
  const overTarget = perTurn !== null && perTurn > report.target_usd_per_turn;
  const billedTokens = report.usage.input_tokens + report.usage.output_tokens;
  return (
    <View>
      <View style={styles.tileRow}>
        <Tile
          label={`近 ${report.days} 天花费`}
          value={fmtUsd(report.total_usd)}
          hint={`${fmtDay(report.since)} – ${fmtDay(report.until)}（UTC）`}
        />
        <Tile label="本月累计" value={fmtUsd(report.month_to_date_usd)} hint={`${fmtDay(report.month_start)} 起`} />
        <Tile
          label="每轮对话折算"
          value={perTurn === null ? "–" : `$${perTurn.toFixed(4)}`}
          hint={
            perTurn === null
              ? "这段时间本库没有成功的对话"
              : `${overTarget ? "高于" : "达到"}目标 ≤ $${report.target_usd_per_turn} · ${report.turns} 轮`
          }
          alert={overTarget}
        />
        {report.logged ? (
          <Tile
            label="本库没记录的 token"
            value={`${Math.round(report.logged.unlogged_share * 100)}%`}
            hint={`${fmtTokens(report.logged.unlogged_tokens)} / 账单 ${fmtTokens(billedTokens)}`}
          />
        ) : null}
      </View>

      <ColumnChart
        title="每天花费（UTC）"
        values={report.daily.map((d) => d.usd)}
        labels={report.daily.map((d) => d.day)}
        format={fmtUsd}
        detail={(i) => {
          const d = report.daily[i];
          return `${fmtTokens(d.input_tokens + d.output_tokens)} token · ${d.requests} 次请求`;
        }}
      />

      <Text style={styles.sectionTitle}>按项目</Text>
      <CostBars rows={report.projects.map((p) => ({ key: p.id || "none", ...p }))} />
      <Text style={styles.sectionTitle}>按费用类型</Text>
      <CostBars rows={report.line_items.map((l) => ({ key: l.name, ...l }))} />

      <Text style={styles.detailText}>
        输入 {fmtTokens(report.usage.input_tokens)}（其中命中缓存 {Math.round(report.usage.cached_share * 100)}%）· 输出{" "}
        {fmtTokens(report.usage.output_tokens)} · {report.usage.requests} 次请求
      </Text>
      {report.warnings?.length ? (
        <Text style={styles.errorText}>token 用量没读到（金额不受影响）：{report.warnings.join("；")}</Text>
      ) : null}
      {report.truncated.length ? (
        <Text style={styles.warnText}>本库日志读取不完整：{report.truncated.join("、")}。</Text>
      ) : null}
      <Note>
        数据来自 OpenAI 组织账单（Costs / Usage API），包含所有环境和所有密钥，按 UTC 自然日统计，最近几个小时的花费会延迟入账。
        每轮折算 = 账单总额 ÷ 本库成功的对话轮数；开发、评测的花费也算在里面，所以会偏高，把它们拆到独立项目后看线上项目最准。
        本库没记录的 token = 账单里的对话 token − 本库 llm_call_logs 的记录（不含 embedding），差额来自开发库、评测脚本和关了日志的调用。
        服务器缓存 10 分钟，点“刷新”会重新读取。
      </Note>
    </View>
  );
}

function QuotaSection({ report, tz }: { report: QuotaReport; tz: string }) {
  return (
    <View>
      {report.current ? (
        <View style={styles.quotaCurrent}>
          <Text style={styles.detailTitle}>
            当前这一段（{report.incidents.length ? "上次恢复" : `近 ${report.days} 天起`}{" "}
            {fmtWhen(report.current.period_start, tz)} 至今）：已对话 {report.current.turns} 轮 · 共{" "}
            {fmtTokens(report.current.tokens)} token
          </Text>
          <SpendBar split={report.current.split} />
        </View>
      ) : (
        <Text style={[styles.errorText, { marginVertical: spacing.sm }]}>
          额度现在是耗光状态：最近一次失败之后还没有成功的对话。
        </Text>
      )}

      {report.incidents.length === 0 ? (
        <Text style={styles.hint}>近 {report.days} 天没有遇到额度耗光。</Text>
      ) : (
        report.incidents.map((inc) => (
          <View key={inc.exhausted_at} style={styles.quotaRow}>
            <Text style={styles.detailText}>
              <Text style={{ fontWeight: "700" }}>{fmtWhen(inc.exhausted_at, tz)} 耗光</Text>
              {inc.recovered_at ? ` · ${fmtWhen(inc.recovered_at, tz)} 恢复` : " · 仍未恢复"}
              {inc.failed_turns ? ` · 期间失败 ${inc.failed_turns} 轮` : ""}
            </Text>
            <Text style={styles.detailText}>
              耗光前这一段（{fmtWhen(inc.period_start, tz)} 起）共对话{" "}
              <Text style={{ fontWeight: "700" }}>
                {inc.turns}
                {inc.period_start === report.since ? "+" : ""}
              </Text>{" "}
              轮 · {fmtTokens(inc.tokens)} token
              {inc.period_start === report.since
                ? "（从统计范围的开头算起，更早的对话不在范围内，实际更多；拉长天数可看全）"
                : ""}
            </Text>
            <SpendBar split={inc.split} />
          </View>
        ))
      )}
      {report.truncated.length ? (
        <Text style={styles.warnText}>读取不完整：{report.truncated.join("、")}。</Text>
      ) : null}
      <Note>
        耗光 = OpenAI 返回 insufficient_quota（普通的每分钟限流不算）；下一轮成功的对话视为已充值恢复。
        对话 token 含回复、路由、记忆、摘要、任务卡；知识卡片含卡片生成与内容检索。对话轮数含内部账号，因为它们花的是同一份额度。
      </Note>
    </View>
  );
}

function TopicBars({ categories }: { categories: Overview["topics"]["categories"] }) {
  if (!categories.length) {
    return <Text style={styles.hint}>这个范围内还没有带话题的对话。</Text>;
  }
  const max = Math.max(...categories.map((c) => c.turns));
  return (
    <View>
      {categories.map((c) => (
        <View key={c.key} style={styles.hbarRow}>
          <Text style={styles.hbarLabel} numberOfLines={1}>
            {c.label}
          </Text>
          <View style={styles.hbarTrack}>
            <View style={[styles.hbar, { width: `${Math.max(2, (c.turns / max) * 100)}%` }]} />
          </View>
          <Text style={styles.hbarValue}>
            {c.turns} · {Math.round(c.share * 100)}%
          </Text>
        </View>
      ))}
    </View>
  );
}

// ── Styles ───────────────────────────────────────────────────────────────────
const styles = StyleSheet.create({
  wrap: {
    backgroundColor: colors.surfaceSecondary, borderRadius: radius.lg, borderWidth: 1,
    borderColor: colors.border, padding: spacing.lg, marginBottom: spacing.lg,
  },
  titleRow: { flexDirection: "row", alignItems: "center", gap: spacing.sm, marginBottom: spacing.md },
  sourceBar: { marginBottom: spacing.sm },
  featureSearch: {
    color: INK, borderWidth: 1, borderColor: colors.border, borderRadius: radius.sm,
    paddingHorizontal: spacing.sm, paddingVertical: spacing.xs, marginBottom: spacing.sm,
  },
  featureControls: {
    flexDirection: "row", flexWrap: "wrap", justifyContent: "space-between",
    alignItems: "center", gap: spacing.sm, marginVertical: spacing.sm,
  },
  featureControlGroup: { flexDirection: "row", flexWrap: "wrap", alignItems: "center", gap: 4 },
  featureChart: {
    borderRadius: radius.md, borderWidth: 1, borderColor: colors.border,
    backgroundColor: colors.surface, padding: spacing.sm, marginVertical: spacing.sm,
  },
  featureTreeTools: { alignItems: "flex-end", marginBottom: spacing.xs },
  featureTreeRoot: { backgroundColor: colors.surfaceSecondary },
  featureTreeBranch: { minHeight: 44, justifyContent: "center" },
  featureTreeLabel: { flex: 1, flexDirection: "row", alignItems: "center", gap: 6 },
  featureTreeChildren: {
    marginLeft: spacing.sm, paddingLeft: spacing.xs, borderLeftWidth: 1, borderColor: colors.border, gap: 3,
  },
  featureChartTick: { color: INK_MUTED, fontSize: 11 },
  featureChartRow: { paddingHorizontal: spacing.sm, paddingVertical: spacing.xs, borderRadius: radius.sm, gap: 4 },
  featureChartHeading: { flexDirection: "row", justifyContent: "space-between", alignItems: "center", gap: spacing.sm },
  featureChartLabel: { color: INK, fontSize: 13, fontWeight: "600", flexShrink: 1 },
  featureChartValue: { color: INK, fontSize: 13, fontWeight: "700", fontVariant: ["tabular-nums"] },
  featureChartDetail: { color: INK_SECONDARY, fontSize: 11 },
  featureChartTrack: { height: 12, borderRadius: radius.sm, backgroundColor: colors.border, overflow: "hidden" },
  featureChartFill: { height: "100%", borderRadius: radius.sm, backgroundColor: MARK },
  title: { fontSize: 18, fontWeight: "800", color: INK },

  filterRow: { flexDirection: "row", flexWrap: "wrap", alignItems: "center", gap: 6, marginBottom: spacing.md },
  filterGap: { width: spacing.sm },
  chip: {
    paddingVertical: 6, paddingHorizontal: 12, borderRadius: radius.md,
    borderWidth: 1, borderColor: colors.border, backgroundColor: colors.surfaceSecondary,
  },
  chipSmall: { paddingVertical: 3, paddingHorizontal: 8 },
  chipActive: { backgroundColor: MARK, borderColor: MARK },
  chipText: { color: INK, fontSize: 12 },
  chipTextActive: { color: "#fff", fontWeight: "600" },
  refreshBtn: {
    marginLeft: "auto", paddingVertical: 6, paddingHorizontal: 12, borderRadius: radius.md,
    backgroundColor: MARK,
  },
  refreshText: { color: "#fff", fontSize: 12, fontWeight: "600" },

  errorText: { color: colors.error, fontSize: 13, marginBottom: spacing.sm },
  warnText: { color: INK_SECONDARY, fontSize: 12, marginBottom: spacing.sm, lineHeight: 18 },

  tileRow: { flexDirection: "row", flexWrap: "wrap", gap: spacing.sm, marginBottom: spacing.md },
  tile: {
    flexGrow: 1, flexBasis: 130, borderRadius: radius.md, borderWidth: 1,
    borderColor: colors.border, padding: spacing.md,
  },
  tileValue: { fontSize: 22, fontWeight: "800", color: INK },
  tileValueAlert: { color: colors.error },
  tileLabel: { fontSize: 12, color: INK_SECONDARY, marginTop: 2 },
  tileHint: { fontSize: 11, color: INK_MUTED, marginTop: 2 },

  multiples: { flexDirection: "row", flexWrap: "wrap", gap: spacing.sm, marginBottom: spacing.md },
  panel: {
    flexGrow: 1, flexBasis: 260, borderRadius: radius.md, borderWidth: 1,
    borderColor: colors.border, padding: spacing.md,
  },
  // A full-width panel on its own row. `panel`'s flexBasis is a width inside a
  // row of panels, but in a column it becomes a fixed height and clips.
  panelBlock: {
    borderRadius: radius.md, borderWidth: 1, borderColor: colors.border,
    padding: spacing.md, marginBottom: spacing.md,
  },
  moreLink: { fontSize: 12, color: colors.brand, fontWeight: "600", marginTop: spacing.xs },
  panelHead: { flexDirection: "row", justifyContent: "space-between", alignItems: "center" },
  panelTitle: { fontSize: 12, fontWeight: "700", color: INK_SECONDARY, marginBottom: 4 },
  segment: { flexDirection: "row", gap: 4 },
  chartCaption: { fontSize: 12, color: INK, marginBottom: 6 },
  plot: {
    height: CHART_H, flexDirection: "row", alignItems: "flex-end",
    borderBottomWidth: 1, borderBottomColor: colors.border,
  },
  slot: { flex: 1, height: "100%", justifyContent: "flex-end", alignItems: "center", paddingHorizontal: 1 },
  // <= 24px, rounded data-end, square at the baseline.
  column: { width: "70%", maxWidth: 24, borderTopLeftRadius: 4, borderTopRightRadius: 4 },
  axis: { flexDirection: "row", marginTop: 3 },
  axisText: { flex: 1, fontSize: 9, color: INK_MUTED, textAlign: "center" },
  axisTick: { flex: 1, fontSize: 9, color: INK_MUTED },

  sectionTitle: { fontSize: 13, fontWeight: "700", color: INK_SECONDARY, marginTop: spacing.sm },
  hint: { fontSize: 12, color: INK_MUTED, marginTop: 2, marginBottom: spacing.sm },
  legendRow: { flexDirection: "row", flexWrap: "wrap", alignItems: "center", gap: 6, marginBottom: spacing.sm },
  legendItem: { flexDirection: "row", alignItems: "center", gap: 4 },
  legendSwatch: { width: 12, height: 12, borderRadius: 3 },
  legendText: { fontSize: 11, color: INK_SECONDARY, marginRight: 6 },

  matrixScroll: { marginBottom: spacing.sm },
  matrixHeader: {
    flexDirection: "row", alignItems: "flex-end", borderBottomWidth: 1,
    borderBottomColor: colors.border, paddingBottom: 4,
  },
  th: { fontSize: 11, fontWeight: "700", color: INK_SECONDARY },
  dayHead: { width: CELL, textAlign: "center", fontSize: 9 },
  matrixRow: {
    flexDirection: "row", alignItems: "center", paddingVertical: 4,
    borderBottomWidth: StyleSheet.hairlineWidth, borderBottomColor: colors.border,
  },
  name: { fontSize: 12, fontWeight: "600", color: INK },
  matrixUserLink: { fontSize: 12, fontWeight: "700", color: colors.brand, textDecorationLine: "underline" },
  email: { fontSize: 10, color: INK_MUTED },
  reviewLink: { alignSelf: "flex-start", paddingVertical: 4, paddingRight: 8 },
  reviewLinkText: { fontSize: 12, fontWeight: "600", color: INK_SECONDARY, textDecorationLine: "underline" },
  td: { fontSize: 12, color: INK },
  cellHit: { width: CELL, height: CELL, alignItems: "center", justifyContent: "center" },
  // 2px of surface between neighbours comes from the cell being 26 in a 30 slot.
  cell: { width: CELL - 4, height: CELL - 4, borderRadius: 4, alignItems: "center", justifyContent: "center" },
  cellEmpty: { borderWidth: 1, borderColor: colors.border },
  cellText: { fontSize: 11, fontWeight: "700", color: INK },
  flagBtn: {
    width: 84, marginLeft: 6, paddingVertical: 4, borderRadius: radius.sm,
    borderWidth: 1, borderColor: colors.border, alignItems: "center",
  },
  flagText: { fontSize: 11, color: INK_SECONDARY },
  searchName: { flex: 1, paddingRight: spacing.sm },
  searchCount: { width: 44, textAlign: "right" },
  searchBold: { fontWeight: "700" },

  detailTitle: { fontSize: 13, fontWeight: "700", color: INK },
  detailText: { fontSize: 12, color: INK, marginTop: 4 },
  detailGroup: { marginTop: spacing.md },
  detailPager: {
    flexDirection: "row", flexWrap: "wrap", alignItems: "center", justifyContent: "flex-end",
    gap: spacing.sm, marginTop: spacing.sm,
  },
  pushSearch: {
    borderWidth: 1, borderColor: colors.border, borderRadius: radius.md,
    color: INK, backgroundColor: colors.surface, paddingHorizontal: spacing.sm,
    paddingVertical: 8, marginVertical: spacing.sm, fontSize: 13,
  },
  pushFilters: { marginBottom: spacing.sm },

  hbarRow: { flexDirection: "row", alignItems: "center", gap: spacing.sm, marginVertical: 3 },
  hbarLabel: { width: 64, fontSize: 12, color: INK },
  hbarTrack: { flex: 1, height: 14, justifyContent: "center" },
  hbar: {
    height: 14, backgroundColor: MARK,
    borderTopRightRadius: 4, borderBottomRightRadius: 4,
  },
  hbarValue: { width: 72, fontSize: 11, color: INK_SECONDARY, textAlign: "right" },
  costLabel: { width: 160, fontSize: 12, color: INK },
  costValue: { width: 96, fontSize: 11, color: INK_SECONDARY, textAlign: "right" },
  topicWrap: { flexDirection: "row", flexWrap: "wrap", gap: 6 },
  topicChip: {
    flexDirection: "row", alignItems: "center", gap: 6, maxWidth: 260,
    paddingVertical: 4, paddingHorizontal: 8, borderRadius: radius.pill,
    borderWidth: 1, borderColor: colors.border,
  },
  topicText: { fontSize: 11, color: INK, flexShrink: 1 },
  topicCount: { fontSize: 11, color: INK_MUTED },

  spendTrack: {
    flexDirection: "row", gap: 2, borderRadius: 4, overflow: "hidden", marginTop: 6,
  },
  spendLegend: { flexDirection: "row", flexWrap: "wrap", gap: 10, marginTop: 6 },
  quotaCurrent: {
    borderRadius: radius.md, backgroundColor: colors.surface, padding: spacing.md,
    marginVertical: spacing.sm,
  },
  postRow: {
    paddingVertical: 8, borderTopWidth: StyleSheet.hairlineWidth, borderTopColor: colors.border,
  },
  postMeta: { fontSize: 11, color: INK_MUTED },
  postTitle: { fontSize: 13, fontWeight: "600", color: colors.brandPrimary, marginVertical: 2 },
  feedbackRow: {
    paddingVertical: spacing.sm, borderTopWidth: StyleSheet.hairlineWidth,
    borderTopColor: colors.border, gap: 5,
  },
  feedbackMetaRow: { flexDirection: "row", flexWrap: "wrap", alignItems: "center", gap: 8 },
  feedbackBadge: {
    fontSize: 11, fontWeight: "700", color: colors.brandPrimary,
    backgroundColor: "#EEE9FF", paddingHorizontal: 8, paddingVertical: 3, borderRadius: radius.pill,
  },
  feedbackBadgeNegative: { color: colors.error, backgroundColor: "#FFF0F0" },
  feedbackPrompt: { fontSize: 12, color: INK_SECONDARY, lineHeight: 18 },
  feedbackResponse: { fontSize: 13, color: INK, lineHeight: 19 },
  quotaRow: {
    paddingVertical: spacing.sm, borderTopWidth: StyleSheet.hairlineWidth,
    borderTopColor: colors.border,
  },

});
