import { useEffect, useRef, useState } from "react";
import { ActivityIndicator, Pressable, StyleSheet, Text, View } from "react-native";

import { NuriTextInput } from "@/src/keyboard/AppKeyboard";
import { colors, radius, spacing } from "@/src/theme";
import { Collapsible } from "./AdminParts";

const platforms = {
  xiaohongshu: "小红书", facebook: "Facebook", instagram: "Instagram", youtube: "YouTube",
};
const outcomes = { item: "仅此作品", creator_all: "该博主全部作品供选", reject: "建议退回" };
type Platform = keyof typeof platforms;
type Scope = "item" | "creator";
type Proposal = keyof typeof outcomes;
type Props = { adminKey: string; backend: string };
type Draft = {
  platform: Platform; scope: Scope; url: string; title: string; topic: string; stage: string;
  age_min_months: string; age_max_months: string;
};
type Candidate = Omit<Draft, "age_min_months" | "age_max_months"> & {
  age_min_months: number | null; age_max_months: number | null;
};

const empty: Draft = {
  platform: "xiaohongshu", scope: "item", url: "", title: "", topic: "", stage: "",
  age_min_months: "", age_max_months: "",
};
const emptyReview = { proposal: "" as Proposal | "", evidence_ref: "", rationale: "" };

async function request(props: Props, path: "" | "/preview" | "/review-preview", signal: AbortSignal, body?: object) {
  const response = await fetch(props.backend + "/admin/content-pool" + path, {
    method: body ? "POST" : "GET",
    headers: {
      "x-admin-key": props.adminKey, "x-nuri-dashboard-source": "testing",
      ...(body ? { "content-type": "application/json" } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
    signal, cache: "no-store", redirect: "error",
  });
  if (!path && response.status === 404) return null;
  if (response.status === 403) throw new Error("无权查看 Alpha 内容池，请检查后台登录和测试环境。");
  if (response.status === 422) throw new Error("请核对平台、公开原链接、收录范围和必填项。暂不支持跳转短链。");
  if (!response.ok) throw new Error("暂时无法读取内容池，请重试。");
  const data = await response.json();
  if (data?.mode !== "preview_only" || (path
    ? data.saved !== false || data.verified !== false || data.approved !== false || data.eligible !== false
    : data.can_submit !== false || data.can_approve !== false)) {
    throw new Error("无法确认预览模式，操作已停止。");
  }
  return data;
}

function Button({ label, onPress, active, disabled, primary }: {
  label: string; onPress?: () => void; active?: boolean; disabled?: boolean; primary?: boolean;
}) {
  return <Pressable accessibilityRole="button" accessibilityState={{ selected: active, disabled }}
    disabled={disabled} onPress={onPress}
    style={[s.button, active && s.selected, primary && s.primary, disabled && s.disabled]}>
    <Text style={[s.label, primary && s.white]}>{label}</Text>
  </Pressable>;
}

function Field({ label, value, change, max, hint, numeric, lines }: {
  label: string; value: string; change: (text: string) => void; max: number;
  hint?: string; numeric?: boolean; lines?: boolean;
}) {
  return <View style={s.field}>
    <Text style={s.label}>{label}</Text>
    <NuriTextInput accessibilityLabel={label} placeholder={hint} placeholderTextColor={colors.onSurfaceTertiary}
      value={value} onChangeText={change} maxLength={max} multiline={lines}
      autoCapitalize="none" autoCorrect={false} keyboardType={numeric ? "number-pad" : "default"}
      style={[s.input, lines && s.multiline]} />
  </View>;
}

function Intake(props: Props) {
  const [draft, setDraft] = useState(empty);
  const [review, setReview] = useState(emptyReview);
  const [candidate, setCandidate] = useState<Candidate | null>(null);
  const [proposal, setProposal] = useState<Proposal | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const pending = useRef<AbortController | null>(null);
  useEffect(() => () => pending.current?.abort(), []);

  function invalidate() {
    pending.current?.abort();
    pending.current = null;
    setBusy(false);
    setError("");
    setProposal(null);
  }
  function edit(change: Partial<Draft>) {
    invalidate();
    setCandidate(null);
    setReview(emptyReview);
    setDraft(previous => ({ ...previous, ...change }));
  }
  function revise(change: Partial<typeof emptyReview>) {
    invalidate();
    setReview(previous => ({ ...previous, ...change }));
  }

  async function preview(reviewing: boolean) {
    if (pending.current) return;
    const lo = draft.age_min_months.trim(), hi = draft.age_max_months.trim();
    if ((lo || hi) && (!/^\d{1,3}$/.test(lo) || !/^\d{1,3}$/.test(hi) || Number(lo) > Number(hi))) {
      setError("请填写完整的最小和最大月龄，或同时留空。");
      return;
    }
    const submitted = reviewing ? candidate : {
      ...draft, age_min_months: lo ? Number(lo) : null, age_max_months: hi ? Number(hi) : null,
    };
    if (!submitted) return;
    const controller = new AbortController();
    pending.current = controller;
    setBusy(true);
    setError("");
    setProposal(null);
    try {
      const data = await request(props, reviewing ? "/review-preview" : "/preview", controller.signal,
        reviewing ? { candidate: submitted, ...review } : submitted);
      if (controller.signal.aborted) return;
      const row = data?.candidate;
      if (row?.platform !== draft.platform || row?.scope !== draft.scope || typeof row.url !== "string"
        || !row.url.startsWith("https://") || (reviewing && (row.url !== submitted.url || data.proposal !== review.proposal))) {
        throw new Error("返回的预览与当前内容不一致，请重新核对。");
      }
      if (reviewing) setProposal(data.proposal);
      else setCandidate(row);
    } catch (e) {
      if (!controller.signal.aborted) setError(e instanceof Error ? e.message : "预览失败，请重试。");
    } finally {
      if (pending.current === controller) {
        pending.current = null;
        setBusy(false);
      }
    }
  }

  const creator = draft.scope === "creator";
  const allowed = creator ? "creator_all" : "item";
  const ready = [draft.url, draft.title, draft.topic, draft.stage].every(value => value.trim());
  const reviewReady = review.proposal && review.rationale.trim() && review.evidence_ref.trim();
  return <View style={s.stack} testID="content-pool-intake">
    <Text style={s.notice}>仅限 Alpha 预览。草稿和审核意见不会保存，关闭面板后清空。未开放入池或推送。</Text>
    <Text style={s.heading}>1　手工收录</Text>
    <View style={s.row}>
      {(["item", "creator"] as const).map(scope =>
        <Button key={scope} label={scope === "item" ? "单篇作品" : "整位博主"} active={draft.scope === scope}
          onPress={() => { if (draft.scope !== scope) edit({ scope, url: "", title: "" }); }} />)}
    </View>
    <View style={s.row}>
      {(Object.keys(platforms) as Platform[]).map(platform =>
        <Button key={platform} label={platforms[platform]} active={draft.platform === platform}
          onPress={() => { if (draft.platform !== platform) edit({ platform, url: "" }); }} />)}
    </View>
    <Field label={creator ? "博主主页链接" : "作品原链接"} hint="https://" value={draft.url}
      change={url => edit({ url })} max={2048} />
    <Text style={s.hint}>{creator
      ? "整位博主只扩大可选作品范围。不会自动采集，每篇作品仍需单独核验和审核。"
      : draft.platform === "youtube"
        ? "支持 YouTube 的 watch 和 youtu.be 视频链接，不含播放列表或 Shorts。仅检查格式，不访问视频。"
        : "请粘贴公开作品的完整网址。仅检查链接格式，不会访问来源。"}</Text>
    <Field label={creator ? "博主名称" : "作品题目"} value={draft.title} change={title => edit({ title })} max={180} />
    <Field label="主题" hint="例如亲子阅读" value={draft.topic} change={topic => edit({ topic })} max={80} />
    <Field label="适用阶段" hint="例如幼儿期、学龄前" value={draft.stage} change={stage => edit({ stage })} max={80} />
    <View style={s.row}>
      <Field label="最小月龄（可选）" value={draft.age_min_months} numeric max={3}
        change={age_min_months => edit({ age_min_months })} />
      <Field label="最大月龄（可选）" value={draft.age_max_months} numeric max={3}
        change={age_max_months => edit({ age_max_months })} />
    </View>
    <View style={s.row}>
      {!candidate && <Button label="预览收录内容" primary disabled={!ready || busy} onPress={() => void preview(false)} />}
      <Button label="清空草稿" onPress={() => edit(empty)} />
    </View>
    {candidate && <View style={s.review} testID="content-pool-review">
      <Text style={s.heading}>2　人工审核预览</Text>
      <Text style={s.label}>{platforms[candidate.platform]} · {creator ? "博主主页" : "单篇作品"} · {candidate.title}</Text>
      <Text style={s.hint}>{candidate.topic} · {candidate.stage}
        {candidate.age_min_months !== null ? " · " + candidate.age_min_months + "–" + candidate.age_max_months + " 个月" : ""}</Text>
      <Text selectable style={s.hint}>{candidate.url}</Text>
      <Text style={s.notice}>未核验 · 未入池 · 不可推送</Text>
      <Text style={s.label}>建议审批范围</Text>
      <View style={s.row}>
        {([allowed, "reject"] as Proposal[]).map(option =>
          <Button key={option} label={outcomes[option]} active={review.proposal === option}
            onPress={() => revise({ proposal: option })} />)}
      </View>
      <Field label="审核依据编号" hint="填写内部核验记录编号" value={review.evidence_ref}
        change={evidence_ref => revise({ evidence_ref })} max={160} />
      <Field label="审核意见" hint="说明来源、适龄性和选择理由" value={review.rationale}
        change={rationale => revise({ rationale })} max={500} lines />
      <View style={s.row}>
        <Button label="预览审核意见" primary disabled={!reviewReady || busy} onPress={() => void preview(true)} />
        <Button label="手动入池（未开放）" disabled />
      </View>
      {proposal && <View testID="content-pool-proposal" style={s.stack}>
        <Text style={s.label}>拟议结果 · {outcomes[proposal]}</Text>
        <Text style={s.hint}>{review.evidence_ref} · {review.rationale}</Text>
        <Text style={s.notice}>意见未提交。正式收录需要独立核验记录和具名审核员授权。</Text>
      </View>}
    </View>}
    {busy && <ActivityIndicator accessibilityLabel="正在检查预览" />}
    {!!error && <Text accessibilityRole="alert" style={s.notice}>{error}</Text>}
  </View>;
}

export default function ContentPoolPanel({ adminKey, backend }: Props) {
  const [status, setStatus] = useState<"hidden" | "ready" | "error">("hidden");
  const [retry, setRetry] = useState(0);
  useEffect(() => {
    const controller = new AbortController();
    setStatus("hidden");
    if (adminKey) {
      void request({ adminKey, backend }, "", controller.signal).then(data => {
        if (!controller.signal.aborted && data) setStatus("ready");
      }).catch(() => { if (!controller.signal.aborted) setStatus("error"); });
    }
    return () => controller.abort();
  }, [adminKey, backend, retry]);
  if (!adminKey || status === "hidden") return null;
  return <Collapsible title="高质量内容池" summary="手工收录与审核预览" testID="admin-content-pool">
    {status === "ready" ? <Intake adminKey={adminKey} backend={backend} /> : <View style={s.stack}>
      <Text style={s.notice}>无法确认 Alpha 后台权限或预览服务状态，已暂停操作。</Text>
      <Button label="重试" onPress={() => setRetry(n => n + 1)} />
    </View>}
  </Collapsible>;
}

const s = StyleSheet.create({
  stack: { gap: 10 },
  field: { gap: 5, minWidth: 125, flexGrow: 1, flexShrink: 1 },
  row: { flexDirection: "row", flexWrap: "wrap", gap: spacing.sm, alignItems: "center" },
  heading: { color: colors.onSurface, fontWeight: "700", fontSize: 16 },
  label: { color: colors.onSurface, fontWeight: "600", fontSize: 14 },
  hint: { color: colors.onSurfaceSecondary, fontSize: 13, lineHeight: 20 },
  notice: { color: "#854221", lineHeight: 20, fontSize: 13 },
  input: { borderRadius: radius.sm, borderWidth: 1, borderColor: colors.borderStrong, minHeight: 40,
    padding: 10, fontSize: 14, color: colors.onSurface, backgroundColor: "#FFFFFF" },
  multiline: { minHeight: 72, textAlignVertical: "top" },
  review: { gap: 10, backgroundColor: "#F9F4EF", borderRadius: radius.md, padding: 12 },
  button: { paddingHorizontal: 12, paddingVertical: 9, borderRadius: radius.sm, borderWidth: 1,
    borderColor: colors.borderStrong, minHeight: 40, justifyContent: "center" },
  selected: { backgroundColor: colors.brandTertiary, borderColor: colors.brand },
  primary: { backgroundColor: "#67475A" },
  white: { color: colors.onBrandPrimary },
  disabled: { opacity: 0.55 },
});
