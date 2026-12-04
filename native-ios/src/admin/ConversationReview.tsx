import { useEffect, useState, type ReactNode } from "react";
import { ActivityIndicator, Image, Modal, Pressable, ScrollView, StyleSheet, Text, View } from "react-native";

import { colors, radius, spacing } from "@/src/theme";

type Session = { id: string; title: string; created_at: string };
type Message = {
  id: string;
  created_at: string;
  role: "user" | "ai";
  text: string;
  rating: "like" | "dislike" | null;
  image_available: boolean;
};
type Page<T> = { items: T[]; next_cursor: string | null };
type ReviewProps = {
  adminKey: string;
  backend: string;
  userId: string;
  userName: string;
  formatTime: (timestamp: string) => string;
  onClose: () => void;
};

export default function ConversationReview(props: ReviewProps) {
  const [session, setSession] = useState<Session | null>(null);
  return (
    <Modal visible transparent animationType="fade" onRequestClose={props.onClose}>
      <View style={styles.backdrop}>
        <View style={styles.panel} testID="conversation-review">
          <View style={styles.header}>
            <View style={styles.headerTitle}>
              <Text style={styles.title} accessibilityRole="header">问答复盘</Text>
              <Text numberOfLines={1} style={styles.hint}>{props.userName}</Text>
            </View>
            <Action label="关闭" onPress={props.onClose} />
          </View>
          {session ? (
            <View style={styles.sessionHeader}>
              <Action label="返回会话列表" onPress={() => setSession(null)} />
              <Text numberOfLines={2} style={[styles.label, styles.headerTitle]}>{session.title}</Text>
            </View>
          ) : null}
          <Text style={styles.hint}>仅供授权人员内部复盘。照片按需加载。</Text>
          {session ? (
            <ReviewPage<Message> key={session.id} {...props} sessionId={session.id} empty="这页没有可查看的消息。"
              renderItem={(message) => (
                <View key={message.id} style={[styles.message, message.role === "user" && styles.parentMessage]}>
                  <Text style={styles.label}>
                    {message.role === "user" ? "家长" : "Nuri"} · {props.formatTime(message.created_at)}
                    {message.rating === "like" ? " · 点赞" : message.rating === "dislike" ? " · 点踩" : ""}
                  </Text>
                  <Text style={styles.messageText}>{message.text || "（无文本）"}</Text>
                  {message.image_available ? (
                    <ConversationPhotos adminKey={props.adminKey} backend={props.backend}
                      userId={props.userId} sessionId={session.id} messageId={message.id} />
                  ) : null}
                </View>
              )}
            />
          ) : (
            <ReviewPage<Session> {...props} empty="这个账号暂无可复盘的会话。"
              renderItem={(item) => (
                <Pressable key={item.id} style={styles.session} accessibilityRole="button"
                  onPress={() => setSession(item)} testID="conversation-review-session">
                  <Text style={styles.label}>{item.title}</Text>
                  <Text style={styles.hint}>{props.formatTime(item.created_at)}</Text>
                </Pressable>
              )}
            />
          )}
        </View>
      </View>
    </Modal>
  );
}

function ConversationPhotos({ adminKey, backend, userId, sessionId, messageId }:
  Pick<ReviewProps, "adminKey" | "backend" | "userId"> & { sessionId: string; messageId: string }) {
  const [open, setOpen] = useState(false);
  const [index, setIndex] = useState<number | null>(null);
  const [images, setImages] = useState<(string | null)[] | null>(null);
  const [error, setError] = useState("");
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    if (!open) return;
    const controller = new AbortController();
    const params = new URLSearchParams({ user_id: userId, session_id: sessionId, message_id: messageId });
    if (index !== null) params.set("index", String(index));
    const load = async () => {
      try {
        const response = await fetch(backend + "/admin/usage/conversations/photos?" + params, {
          headers: { "x-admin-key": adminKey }, signal: controller.signal, cache: "no-store",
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
  }, [adminKey, backend, userId, sessionId, messageId, open, index, attempt]);

  function select(next: number | null) {
    setIndex(next);
    setImages(null);
    setError("");
  }

  return (
    <View style={styles.photos}>
      <View style={styles.photoControls}>
        <Action label={open ? "收起照片" : "查看照片"} onPress={() => { select(null); setOpen(!open); }} />
        {open && index !== null ? <Action label="返回缩略图" onPress={() => select(null)} /> : null}
      </View>
      {open && (error ? (
        <View style={styles.status}>
          <Text style={styles.hint} accessibilityRole="alert">{error}</Text>
          <Action label="重试照片" onPress={() => { setError(""); setAttempt((value) => value + 1); }} />
        </View>
      ) : images ? (
        !images.length ? <Text style={styles.hint}>照片已不可用。</Text> : index === null ? (
          <View style={styles.photoControls}>
            {images.map((uri, position) => (
              <Pressable key={position} accessibilityRole="button" accessibilityLabel={"查看原图 " + (position + 1)}
                onPress={() => select(position)}>
                {uri ? <Image source={{ uri }} resizeMode="cover" style={styles.thumbnail} />
                  : <Text style={styles.hint}>预览原图</Text>}
              </Pressable>
            ))}
          </View>
        ) : (
          <Image source={{ uri: images[0] ?? undefined }} resizeMode="contain" style={styles.photo} accessibilityLabel="会话照片原图" />
        )
      ) : <ActivityIndicator accessibilityLabel="正在读取照片" color={colors.brand} />)}
    </View>
  );
}

function ReviewPage<T>({
  adminKey, backend, userId, sessionId, empty, renderItem,
}: Pick<ReviewProps, "adminKey" | "backend" | "userId"> & {
  sessionId?: string;
  empty: string;
  renderItem: (item: T) => ReactNode;
}) {
  const [cursors, setCursors] = useState<(string | null)[]>([null]);
  const [page, setPage] = useState<Page<T> | null>(null);
  const [error, setError] = useState("");
  const [attempt, setAttempt] = useState(0);
  const cursor = cursors[cursors.length - 1];

  useEffect(() => {
    const controller = new AbortController();
    const params = new URLSearchParams({ user_id: userId });
    if (sessionId) params.set("session_id", sessionId);
    if (cursor) params.set("cursor", cursor);
    const load = async () => {
      try {
        const response = await fetch(backend + "/admin/usage/conversations?" + params, {
          headers: { "x-admin-key": adminKey },
          signal: controller.signal,
          cache: "no-store",
        });
        if (!response.ok) {
          const message = response.status === 403 ? "这个账号的对话当前不可查看，或后台权限已失效。"
            : response.status === 404 ? "该账号或会话已不存在。" : "暂时无法读取对话，请重试。";
          if (!controller.signal.aborted) setError(message);
          return;
        }
        const data = await response.json() as Page<T>;
        if (!controller.signal.aborted) setPage(data);
      } catch {
        if (!controller.signal.aborted) setError("暂时无法读取对话，请重试。");
      }
    };
    void load();
    return () => controller.abort();
  }, [adminKey, backend, userId, sessionId, cursor, attempt]);

  function goTo(next: (string | null)[]) {
    setPage(null);
    setError("");
    setCursors(next);
  }

  return (
    <>
      <ScrollView key={cursor ?? "first-page"} style={styles.scroll} contentContainerStyle={styles.content}>
        {error ? (
          <View style={styles.status}>
            <Text style={styles.hint} accessibilityRole="alert">{error}</Text>
            <Action label="重试" onPress={() => { setError(""); setAttempt((value) => value + 1); }} />
          </View>
        ) : page ? (
          page.items.length ? page.items.map(renderItem) : <Text style={styles.hint}>{empty}</Text>
        ) : <ActivityIndicator accessibilityLabel="正在读取对话" color={colors.brand} />}
      </ScrollView>
      {cursors.length > 1 || page?.next_cursor ? (
        <View style={styles.pager}>
          <Action label="上一页" onPress={() => goTo(cursors.slice(0, -1))} disabled={cursors.length <= 1} />
          <Text style={styles.hint}>第 {cursors.length} 页</Text>
          <Action label="下一页" onPress={() => goTo([...cursors, page?.next_cursor ?? null])} disabled={!page?.next_cursor} />
        </View>
      ) : null}
    </>
  );
}

function Action({ label, onPress, disabled }: {
  label: string;
  onPress: () => void;
  disabled?: boolean;
}) {
  return (
    <Pressable accessibilityRole="button" accessibilityState={{ disabled }} disabled={disabled} onPress={onPress}
      style={[styles.action, disabled && styles.disabled]}>
      <Text style={styles.label}>{label}</Text>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  backdrop: { flex: 1, justifyContent: "center", alignItems: "center", padding: 16, backgroundColor: "#30233577" },
  panel: { width: "100%", maxWidth: 820, height: "88%", maxHeight: 820, backgroundColor: "#FFF9F4", borderRadius: radius.lg, padding: 16, gap: 12 },
  header: { flexDirection: "row", justifyContent: "space-between", alignItems: "center", gap: spacing.sm },
  headerTitle: { flex: 1, minWidth: 0 },
  title: { fontSize: 21, fontWeight: "700", color: colors.onSurface },
  label: { color: colors.onSurface, fontSize: 13, fontWeight: "600" },
  hint: { color: colors.muted, fontSize: 12, lineHeight: 18 },
  action: { borderWidth: 1, borderColor: colors.border, borderRadius: radius.sm, minHeight: 38, paddingHorizontal: 12, justifyContent: "center" },
  disabled: { opacity: 0.4 },
  scroll: { flex: 1, minHeight: 0 },
  content: { gap: spacing.sm },
  session: { borderWidth: 1, borderColor: colors.border, padding: 12, borderRadius: radius.md, gap: 4 },
  sessionHeader: { flexDirection: "row", alignItems: "center", gap: spacing.sm },
  message: { backgroundColor: "#F4EEF6", borderRadius: radius.md, padding: 12, gap: spacing.sm },
  parentMessage: { backgroundColor: "#FBE9E6" },
  messageText: { color: colors.onSurface, fontSize: 14, lineHeight: 22 },
  photos: { gap: spacing.sm },
  photoControls: { flexDirection: "row", flexWrap: "wrap", gap: spacing.sm },
  thumbnail: { width: 88, height: 88, borderRadius: radius.sm },
  photo: { width: "100%", height: 320, borderRadius: radius.sm },
  status: { alignItems: "flex-start", gap: spacing.sm },
  pager: { flexDirection: "row", justifyContent: "space-between", alignItems: "center" },
});
