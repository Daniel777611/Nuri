import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type { ReactNode } from "react";
import { ActivityIndicator, FlatList, Image, Modal, Platform, Pressable, ScrollView, StyleSheet, Text, TextInput, View } from "react-native";

import { colors, radius, spacing } from "@/src/theme";
import ConversationPhotoViewer from "./ConversationPhotoViewer";
import { RecordExecutionLog } from "./ExecutionTracePanel";
import PushHistory from "./PushHistory";
import {
  ConversationExportError, conversationParams, createConversationExport,
  type ConversationMessage as Message, type ConversationPage as Page,
  type ConversationScope, type ExportFormat, type NumberedPage,
} from "./ConversationExport";

type CursorPage = { items: Message[]; next_cursor: string | null };
type PageSize = number | "all";
const PAGE_SIZES: PageSize[] = [30, 50, 100, 200, "all"];
const ALL_BATCH_SIZE = 100;
export type DetailTab = "usage" | "conversation" | "push";
type ReviewProps = ConversationScope & {
  userName: string;
  userEmail?: string | null;
  initialTab: DetailTab;
  usage: ReactNode;
  formatTime: (timestamp: string) => string;
  onClose: () => void;
};
type PhotoSelection = { sessionId: string; messageId: string; index: number };
type PhotoAccess = Pick<ReviewProps, "headers" | "backend" | "userId"> & Omit<PhotoSelection, "index">;

export default function UserDetailDashboard(props: ReviewProps) {
  const [tab, setTab] = useState<DetailTab>(props.initialTab);
  const [day, setDay] = useState(props.day);
  const [photo, setPhoto] = useState<PhotoSelection | null>(null);
  const closePhoto = () => setPhoto(null);

  return (
    <Modal visible transparent animationType="fade" onRequestClose={photo ? closePhoto : props.onClose}>
      <View style={styles.backdrop}>
        <View style={styles.panel} testID="user-detail-dashboard" aria-hidden={Boolean(photo)}
          accessibilityElementsHidden={Boolean(photo)} importantForAccessibility={photo ? "no-hide-descendants" : "auto"}
          pointerEvents={photo ? "none" : "auto"}>
          <View style={styles.layout} testID={tab === "conversation" ? "conversation-review" : undefined}>
            <View style={styles.header}>
              <View style={styles.headerTitle}>
                <Text style={styles.title} accessibilityRole="header">用户详情</Text>
                <Text numberOfLines={1} style={styles.label}>
                  {props.userName}{tab === "conversation" && day ? " · " + day : ""}
                </Text>
                {props.userEmail && props.userEmail !== props.userName ? (
                  <Text numberOfLines={1} style={styles.hint}>{props.userEmail}</Text>
                ) : null}
              </View>
              <Action label="关闭" onPress={props.onClose} />
            </View>
            <View style={styles.tabs}>
              <Action label="功能用量" selected={tab === "usage"} onPress={() => setTab("usage")} />
              <Action label="对话记录" selected={tab === "conversation"} onPress={() => setTab("conversation")} />
              <Action label="推送记录" selected={tab === "push"} onPress={() => setTab("push")} />
            </View>
            {tab === "push" ? (
              <PushHistory userId={props.userId} day={props.day} tz={props.tz} backend={props.backend} headers={props.headers} />
            ) : tab === "usage" ? <ScrollView style={styles.scroll}>{props.usage}</ScrollView> : <>
              <View style={styles.timelineHeader}>
                <Text style={styles.hint}>仅供授权人员复盘。点击照片查看原图。</Text>
                {day ? <Action compact label="查看全部对话" onPress={() => setDay(undefined)} /> : null}
              </View>
              <ReviewPage key={day ?? "all"} {...props} day={day} onOpenPhoto={setPhoto} />
            </>}
          </View>
        </View>
        {photo ? (
          <ConversationOriginalPhoto headers={props.headers} backend={props.backend}
            userId={props.userId} {...photo} onClose={closePhoto} />
        ) : null}
      </View>
    </Modal>
  );
}

export function AccountPushDialog(props: ConversationScope & { name: string; onClose: () => void }) {
  return (
    <Modal visible transparent animationType="fade" onRequestClose={props.onClose}>
      <View style={styles.backdrop}>
        <View style={[styles.panel, { gap: spacing.sm }]} testID="account-push-dialog">
          <View style={styles.header}>
            <View style={styles.headerTitle}>
              <Text style={styles.title}>推送记录</Text>
              <Text numberOfLines={1} style={styles.label}>当前部署 · {props.name}</Text>
            </View>
            <Action label="关闭" onPress={props.onClose} />
          </View>
          <PushHistory {...props} />
        </View>
      </View>
    </Modal>
  );
}

function useConversationPhotos({ headers, backend, userId, sessionId, messageId }: PhotoAccess, index?: number) {
  const [images, setImages] = useState<(string | null)[] | null>(null);
  const [error, setError] = useState("");
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    const controller = new AbortController();
    const params = new URLSearchParams({ user_id: userId, session_id: sessionId, message_id: messageId });
    if (index !== undefined) params.set("index", String(index));
    const load = async () => {
      try {
        const response = await fetch(backend + "/admin/usage/conversations/photos?" + params, {
          headers, signal: controller.signal, cache: "no-store",
        });
        if (!response.ok) {
          if (!controller.signal.aborted) setError(response.status === 404 ? "照片已不可用。" : "无法读取照片。");
          return;
        }
        const data = await response.json() as { photo?: string; thumbnails?: (string | null)[] };
        if (!controller.signal.aborted) setImages(data.photo ? [data.photo] : data.thumbnails ?? []);
      } catch {
        if (!controller.signal.aborted) setError("无法读取照片。");
      }
    };
    void load();
    return () => controller.abort();
  }, [headers, backend, userId, sessionId, messageId, index, attempt]);

  function retry() {
    setImages(null);
    setError("");
    setAttempt((value) => value + 1);
  }

  return { images, error, retry };
}

function ConversationOriginalPhoto({ index, onClose, ...access }: PhotoAccess & {
  index: number;
  onClose: () => void;
}) {
  const { images, error, retry } = useConversationPhotos(access, index);
  const missing = images && !images[0] ? "照片已不可用。" : "";
  return <ConversationPhotoViewer uri={images?.[0] ?? undefined} error={error || missing} onRetry={retry} onClose={onClose} />;
}

function ConversationPhotos({ onOpen, ...access }: PhotoAccess & { onOpen: (index: number) => void }) {
  const { images, error, retry } = useConversationPhotos(access);

  return (
    <View style={styles.photos}>
      {error ? (
        <View style={styles.status}>
          <Text style={styles.hint} accessibilityRole="alert">{error}</Text>
          <Action label="重试照片" onPress={retry} />
        </View>
      ) : images ? (
        images.length ? (
          <View style={styles.photoControls}>
            {images.map((uri, position) => (
              <Pressable key={position} accessibilityRole="button" accessibilityLabel={"查看原图 " + (position + 1)}
                onPress={() => onOpen(position)}>
                {uri ? <Image source={{ uri }} resizeMode="cover" style={styles.thumbnail} />
                  : <Text style={styles.hint}>预览原图</Text>}
              </Pressable>
            ))}
          </View>
        ) : <Text style={styles.hint}>照片已不可用。</Text>
      ) : <ActivityIndicator accessibilityLabel="正在读取照片" color={colors.brand} />}
    </View>
  );
}

function downloadFile(blob: Blob, filename: string) {
  const link = document.createElement("a");
  const url = URL.createObjectURL(blob);
  try {
    link.href = url;
    link.download = filename;
    link.hidden = true;
    document.body.appendChild(link);
    link.click();
  } finally {
    link.remove();
    // Leave time for the browser to consume the download before releasing it.
    setTimeout(() => URL.revokeObjectURL(url), 30_000);
  }
}

function ExportActions({ headers, backend, userId, day, tz, total, snapshot, disabled }: ConversationScope & {
  total: number; snapshot?: string; disabled: boolean;
}) {
  const active = useRef<AbortController | null>(null);
  const [progress, setProgress] = useState("");
  const [error, setError] = useState("");

  // Cancel synchronously on scope change, tab switch or modal close. Even a
  // response already queued for delivery must not trigger a stale download.
  useLayoutEffect(() => {
    setProgress("");
    setError("");
    return () => {
      active.current?.abort();
      active.current = null;
    };
  }, [backend, headers, userId, day, tz]);

  async function start(format: ExportFormat) {
    if (disabled || active.current) return;
    const controller = new AbortController();
    active.current = controller;
    setError("");
    const update = (count: number) => setProgress("正在导出 " + count + " / " + total + " 条…");
    update(0);
    try {
      const file = await createConversationExport({ headers, backend, userId, day, tz }, format,
        { total, snapshot }, controller.signal, update);
      if (active.current === controller) downloadFile(file.blob, file.filename);
    } catch (cause) {
      if (active.current === controller) {
        setError(cause instanceof ConversationExportError ? cause.message : "导出失败，请重试。");
      }
    } finally {
      if (active.current === controller) {
        active.current = null;
        setProgress("");
      }
    }
  }

  return (
    <View style={styles.timelineHeader} testID="conversation-export">
      <View style={styles.tabs}>
        <Action compact label="导出 Word" disabled={disabled || !!progress} onPress={() => void start("docx")} />
        <Action compact label="导出 TXT" disabled={disabled || !!progress} onPress={() => void start("txt")} />
      </View>
      {error ? <Text style={styles.exportError} accessibilityRole="alert">{error}</Text>
        : <Text style={styles.hint} accessibilityLiveRegion="polite">
          {progress || (day ? "导出当天对话" : "导出全部对话")}
        </Text>}
    </View>
  );
}

function ReviewPage({ headers, backend, userId, day, tz, formatTime, onOpenPhoto }:
  Pick<ReviewProps, "headers" | "backend" | "userId" | "day" | "tz" | "formatTime"> & {
    onOpenPhoto: (photo: PhotoSelection) => void;
  }) {
  const [request, setRequest] = useState<{ page: number; size: PageSize }>({ page: 1, size: 30 });
  const [page, setPage] = useState<Page | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  const [attempt, setAttempt] = useState(0);
  const snapshot = useRef<string | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    const params = conversationParams({ userId, day, tz });
    async function read<T>(): Promise<T | null> {
      const response = await fetch(backend + "/admin/usage/conversations?" + params, {
        headers,
        signal: controller.signal,
        cache: "no-store",
      });
      if (!response.ok) {
        const message = response.status === 403 ? "这个账号的对话当前不可查看，或后台权限已失效。"
          : response.status === 404 ? "该账号或会话已不存在。" : "暂时无法读取对话，请重试。";
        if (!controller.signal.aborted) {
          setPage(null);
          setError(message);
        }
        return null;
      }
      return response.json() as Promise<T>;
    }

    async function load() {
      try {
        if (request.size === "all") {
          params.set("page_size", String(ALL_BATCH_SIZE));
          let items: Message[] = [];
          let cursor: string | null = null;
          do {
            if (cursor) params.set("cursor", cursor);
            const data = await read<CursorPage>();
            if (!data || controller.signal.aborted) return;
            items = items.concat(data.items);
            setPage({ items, total: items.length, page: 1 });
            cursor = data.next_cursor;
          } while (cursor);
        } else {
          params.set("page", String(request.page));
          params.set("page_size", String(request.size));
          if (snapshot.current) params.set("snapshot", snapshot.current);
          const data = await read<NumberedPage>();
          if (!data || controller.signal.aborted) return;
          snapshot.current = data.snapshot;
          setPage(data);
        }
      } catch {
        if (!controller.signal.aborted) {
          setPage(null);
          setError("暂时无法读取对话，请重试。");
        }
      } finally {
        if (!controller.signal.aborted) setLoading(false);
      }
    }
    void load();
    return () => controller.abort();
  }, [headers, backend, userId, day, tz, request, attempt]);

  function goTo(next: number, size: PageSize) {
    if (size === "all" || request.size === "all") setPage(null);
    setError("");
    setLoading(true);
    setRequest({ page: next, size });
  }

  const showAll = request.size === "all";
  const items = page && (!loading || showAll) ? page.items : [];

  return (
    <>
      {Platform.OS === "web" ? (
        <ExportActions headers={headers} backend={backend} userId={userId} day={day} tz={tz}
          total={page?.total ?? 0} snapshot={showAll ? undefined : snapshot.current ?? undefined}
          disabled={loading || !!error || !page?.total || (!showAll && !snapshot.current)} />
      ) : null}
      <FlatList
        key={request.page + ":" + request.size}
        style={styles.scroll}
        testID="conversation-review-messages"
        data={items}
        keyExtractor={(message) => JSON.stringify([message.session_id, message.id])}
        renderItem={({ item: message }) => (
          <View style={[styles.message, message.role === "user" && styles.parentMessage]}>
            <Text style={styles.label}>
              {message.role === "user" ? "家长" : "Nuri"} · {formatTime(message.created_at)}
              {message.rating === "like" ? " · 点赞" : message.rating === "dislike" ? " · 点踩" : ""}
            </Text>
            <Text style={styles.messageText}>{message.text || "（无文本）"}</Text>
            {message.image_available ? (
              <ConversationPhotos headers={headers} backend={backend}
                userId={userId} sessionId={message.session_id} messageId={message.id}
                onOpen={(index) => onOpenPhoto({ sessionId: message.session_id, messageId: message.id, index })} />
            ) : null}
            <RecordExecutionLog kind="chat" answer={message.role !== "user"} backend={backend} headers={headers}
              userId={userId} sessionId={message.session_id} recordId={message.id} />
          </View>
        )}
        ListEmptyComponent={error ? (
          <View style={styles.status}>
            <Text style={styles.hint} accessibilityRole="alert">{error}</Text>
            <Action label="重试" onPress={() => { setError(""); setLoading(true); setAttempt((value) => value + 1); }} />
          </View>
        ) : loading ? <ActivityIndicator accessibilityLabel="正在读取对话" color={colors.brand} />
          : <Text style={styles.hint}>这页没有可查看的问答。</Text>}
      />
      {page || showAll ? (
        <ReviewPager pageNumber={page?.page ?? 1} total={page?.total ?? 0} size={request.size}
          loading={loading} onChange={goTo} />
      ) : null}
    </>
  );
}

function ReviewPager({ pageNumber, total, size, loading, onChange }: {
  pageNumber: number;
  total: number;
  size: PageSize;
  loading: boolean;
  onChange: (page: number, size: PageSize) => void;
}) {
  const [sizeMenu, setSizeMenu] = useState(false);
  const [jump, setJump] = useState("");
  const all = size === "all";
  const disabled = loading && !all;
  const last = all ? 1 : Math.max(1, Math.ceil(total / size));
  const firstButton = Math.max(1, Math.min(pageNumber - 2, last - 4));
  const visiblePages = Array.from({ length: Math.min(5, last) }, (_, index) => firstButton + index);
  const destination = Number(jump);
  const validJump = Number.isInteger(destination) && destination >= 1 && destination <= last;

  function navigate(next: number, nextSize = size) {
    if (disabled) return;
    setJump("");
    setSizeMenu(false);
    if (next !== pageNumber || nextSize !== size) onChange(next, nextSize);
  }

  return (
    <View style={styles.pager} testID="conversation-review-pager">
      <View style={[styles.pagerGroup, styles.sizeGroup]}>
        <Text style={styles.hint}>{all && loading ? "已加载 " : "共 "}{total} 条</Text>
        <View>
          <Action label={all ? "全部 ▾" : size + " 条/页 ▾"} accessibilityLabel="每页条数" compact
            expanded={sizeMenu} disabled={disabled} onPress={() => setSizeMenu(!sizeMenu)} />
          {sizeMenu ? (
            <View style={styles.sizeMenu}>
              {PAGE_SIZES.map((option) => (
                <Action key={option} label={option === "all" ? "全部" : option + " 条/页"} compact selected={option === size}
                  onPress={() => navigate(1, option)} />
              ))}
            </View>
          ) : null}
        </View>
      </View>
      {!all ? <View style={styles.pagerGroup}>
        <Action label="‹" accessibilityLabel="上一页" compact
          disabled={disabled || pageNumber <= 1} onPress={() => navigate(pageNumber - 1)} />
        {visiblePages.map((number) => (
          <Action key={number} label={String(number)} accessibilityLabel={"第 " + number + " 页"} compact
            selected={number === pageNumber} disabled={disabled} onPress={() => navigate(number)} />
        ))}
        <Action label="›" accessibilityLabel="下一页" compact
          disabled={disabled || pageNumber >= last} onPress={() => navigate(pageNumber + 1)} />
      </View> : null}
      {!all ? <View style={styles.pagerGroup}>
        <Text style={styles.hint}>前往</Text>
        <TextInput accessibilityLabel="跳转页码" keyboardType="number-pad" returnKeyType="go"
          style={styles.pageInput} value={jump} placeholder={String(pageNumber)} editable={!disabled && last > 1}
          maxLength={String(last).length} onChangeText={(value) => setJump(value.replace(/\D/g, ""))}
          onSubmitEditing={() => { if (validJump) navigate(destination); }} />
        <Text style={styles.hint}>页</Text>
        <Action label="跳转" compact disabled={disabled || !validJump}
          onPress={() => navigate(destination)} />
      </View> : null}
    </View>
  );
}

function Action({ label, accessibilityLabel, onPress, disabled, compact, selected, expanded }: {
  label: string;
  accessibilityLabel?: string;
  onPress: () => void;
  disabled?: boolean;
  compact?: boolean;
  selected?: boolean;
  expanded?: boolean;
}) {
  return (
    <Pressable accessibilityRole="button" accessibilityLabel={accessibilityLabel}
      accessibilityState={{ disabled, selected, expanded }} disabled={disabled} onPress={onPress}
      style={[styles.action, compact && styles.compactAction, selected && styles.selectedAction, disabled && styles.disabled]}>
      <Text style={styles.label}>{label}</Text>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  backdrop: { flex: 1, justifyContent: "center", alignItems: "center", padding: 16, backgroundColor: "#30233577" },
  panel: { width: "100%", maxWidth: 940, height: "92%", maxHeight: 880, backgroundColor: "#FFF9F4", borderRadius: radius.lg, padding: 16 },
  layout: { flex: 1, minHeight: 0, gap: spacing.sm },
  header: { flexDirection: "row", justifyContent: "space-between", alignItems: "center", gap: spacing.sm },
  headerTitle: { flex: 1, minWidth: 0 },
  tabs: { flexDirection: "row", flexWrap: "wrap", gap: spacing.sm },
  timelineHeader: { flexDirection: "row", flexWrap: "wrap", alignItems: "center", justifyContent: "space-between", gap: spacing.xs },
  title: { fontSize: 21, fontWeight: "700", color: colors.onSurface },
  label: { color: colors.onSurface, fontSize: 13, fontWeight: "600" },
  hint: { color: colors.muted, fontSize: 12, lineHeight: 18 },
  exportError: { color: "#A33340", fontSize: 12, lineHeight: 18, flexShrink: 1 },
  action: { borderWidth: 1, borderColor: colors.border, borderRadius: radius.sm, minHeight: 38, paddingHorizontal: 12, justifyContent: "center" },
  compactAction: { minWidth: 32, minHeight: 34, paddingHorizontal: 8, alignItems: "center" },
  selectedAction: { backgroundColor: colors.brandTertiary, borderColor: colors.brand },
  disabled: { opacity: 0.4 },
  scroll: { flex: 1, minHeight: 0 },
  message: { backgroundColor: "#F4EEF6", borderRadius: radius.md, padding: 12, gap: spacing.sm, marginBottom: spacing.sm },
  parentMessage: { backgroundColor: "#FBE9E6" },
  messageText: { color: colors.onSurface, fontSize: 14, lineHeight: 22 },
  photos: { gap: spacing.sm },
  photoControls: { flexDirection: "row", flexWrap: "wrap", gap: spacing.sm },
  thumbnail: { width: 88, height: 88, borderRadius: radius.sm },
  status: { alignItems: "flex-start", gap: spacing.sm },
  pager: { flexDirection: "row", flexWrap: "wrap", justifyContent: "flex-end", alignItems: "center", gap: spacing.sm },
  pagerGroup: { flexDirection: "row", alignItems: "center", gap: 4 },
  sizeGroup: { zIndex: 2 },
  sizeMenu: { position: "absolute", bottom: 40, right: 0, minWidth: 100, gap: 4, padding: 6, backgroundColor: "#FFF9F4", borderColor: colors.border, borderWidth: 1, borderRadius: radius.sm },
  pageInput: { minWidth: 43, minHeight: 34, borderColor: colors.border, borderWidth: 1, borderRadius: radius.sm, paddingHorizontal: 6, color: colors.onSurface, fontSize: 13, textAlign: "center" },
});
