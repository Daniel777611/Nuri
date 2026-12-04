import { useEffect, useMemo, useRef, useState, type ComponentRef } from "react";
import { ActivityIndicator, Image, PanResponder, Platform, Pressable, StyleSheet, Text, View, type ViewStyle } from "react-native";

import { colors, radius, spacing } from "@/src/theme";

type Size = { width: number; height: number };
type Position = { x: number; y: number };
const CENTER = { x: 0, y: 0 };
const ZOOM_STEP = 0.25;
const MAX_ZOOM = 4;
const webPanStyle = Platform.OS === "web" ? ({ touchAction: "none" } as ViewStyle) : undefined;

function panBounds(image: Size, viewport: Size, zoom: number): Position {
  return {
    x: Math.max(0, (image.width * zoom - viewport.width) / 2),
    y: Math.max(0, (image.height * zoom - viewport.height) / 2),
  };
}

function withinBounds(position: Position, limit: Position): Position {
  return {
    x: Math.max(-limit.x, Math.min(limit.x, position.x)),
    y: Math.max(-limit.y, Math.min(limit.y, position.y)),
  };
}

export default function ConversationPhotoViewer({ uri, error, onRetry, onClose }: {
  uri?: string;
  error: string;
  onRetry: () => void;
  onClose: () => void;
}) {
  const [viewport, setViewport] = useState<Size>({ width: 0, height: 0 });
  const [original, setOriginal] = useState<Size | null>(null);
  const [decodeError, setDecodeError] = useState(false);
  const [zoom, setZoom] = useState(1);
  const [position, setPosition] = useState(CENTER);
  const currentPosition = useRef(CENTER);
  const closeButton = useRef<ComponentRef<typeof Pressable>>(null);

  useEffect(() => {
    if (Platform.OS !== "web") return;
    const previous = document.activeElement;
    closeButton.current?.focus();
    return () => {
      if (previous instanceof HTMLElement && previous.isConnected) previous.focus();
    };
  }, []);

  useEffect(() => {
    if (!uri) return;
    let active = true;
    Image.getSize(uri, (width, height) => {
      if (active) setOriginal({ width, height });
    }, () => {
      if (active) setDecodeError(true);
    });
    return () => { active = false; };
  }, [uri]);

  const scaleToFit = original ? Math.min(viewport.width / original.width, viewport.height / original.height) : 0;
  const fitted = original ? { width: original.width * scaleToFit, height: original.height * scaleToFit } : viewport;
  const limits = panBounds(fitted, viewport, zoom);
  const displayPosition = withinBounds(position, limits);
  const canAdjust = Boolean(uri && original && scaleToFit > 0 && !decodeError);
  const pan = useMemo(() => {
    const bounds = { x: limits.x, y: limits.y };
    const canDrag = bounds.x > 0 || bounds.y > 0;
    let origin = CENTER;
    return PanResponder.create({
      onStartShouldSetPanResponder: () => canDrag,
      onMoveShouldSetPanResponder: () => canDrag,
      onPanResponderGrant: () => { origin = withinBounds(currentPosition.current, bounds); },
      onPanResponderMove: (_, { dx, dy }) => {
        const next = withinBounds({ x: origin.x + dx, y: origin.y + dy }, bounds);
        currentPosition.current = next;
        setPosition(next);
      },
    });
  }, [limits.x, limits.y]);

  function zoomTo(requested: number) {
    const nextZoom = Math.max(1, Math.min(MAX_ZOOM, requested));
    const ratio = nextZoom / zoom;
    const scaled = { x: displayPosition.x * ratio, y: displayPosition.y * ratio };
    const nextPosition = withinBounds(scaled, panBounds(fitted, viewport, nextZoom));
    setZoom(nextZoom);
    currentPosition.current = nextPosition;
    setPosition(nextPosition);
  }

  function retry() {
    setDecodeError(false);
    setOriginal(null);
    zoomTo(1);
    onRetry();
  }

  const unavailable = error || (decodeError ? "照片无法显示。" : "");

  return (
    <View style={styles.overlay} testID="conversation-photo-viewer" role="dialog" aria-modal
      accessibilityLabel="照片预览" accessibilityViewIsModal onAccessibilityEscape={onClose}>
      <View style={styles.toolbar}>
        <Text style={styles.title} accessibilityRole="header">照片预览</Text>
        <View style={styles.controls}>
          <ViewerButton label="缩小" text="−" disabled={!canAdjust || zoom <= 1} onPress={() => zoomTo(zoom - ZOOM_STEP)} />
          <Text style={styles.zoom} testID="conversation-photo-zoom">{Math.round(zoom * 100)}%</Text>
          <ViewerButton label="放大" text="+" disabled={!canAdjust || zoom >= MAX_ZOOM} onPress={() => zoomTo(zoom + ZOOM_STEP)} />
          <ViewerButton label="重置缩放" text="重置" disabled={!canAdjust || zoom === 1} onPress={() => zoomTo(1)} />
        </View>
        <Pressable ref={closeButton} accessibilityRole="button" accessibilityLabel="关闭照片预览"
          onPress={onClose} style={styles.button}>
          <Text style={styles.label}>关闭</Text>
        </Pressable>
      </View>
      <View
        testID="conversation-photo-viewport"
        style={[styles.viewport, webPanStyle]}
        onLayout={({ nativeEvent }) => {
          const { width, height } = nativeEvent.layout;
          setViewport({ width, height });
        }}
        {...pan.panHandlers}
      >
        {unavailable ? (
          <View style={styles.status}>
            <Text style={styles.label} accessibilityRole="alert">{unavailable}</Text>
            <ViewerButton label="重试照片" text="重试" onPress={retry} />
          </View>
        ) : canAdjust ? (
          <View
            pointerEvents="none"
            testID="conversation-photo-transform"
            style={{ transform: [{ translateX: displayPosition.x }, { translateY: displayPosition.y }, { scale: zoom }] }}
          >
            <Image source={{ uri }} style={{ width: fitted.width, height: fitted.height }} resizeMode="contain"
              accessibilityLabel="会话照片原图" />
          </View>
        ) : <ActivityIndicator accessibilityLabel="正在读取原图" color={colors.brand} />}
      </View>
    </View>
  );
}

function ViewerButton({ label, text, disabled, onPress }: {
  label: string;
  text: string;
  disabled?: boolean;
  onPress: () => void;
}) {
  return (
    <Pressable accessibilityRole="button" accessibilityLabel={label} accessibilityState={{ disabled }}
      disabled={disabled} onPress={onPress} style={[styles.button, disabled && styles.disabled]}>
      <Text style={styles.label}>{text}</Text>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  overlay: { ...StyleSheet.absoluteFillObject, zIndex: 10, backgroundColor: "#211D25", padding: spacing.sm },
  toolbar: { flexDirection: "row", flexWrap: "wrap", alignItems: "center", justifyContent: "space-between", gap: spacing.sm, padding: spacing.sm },
  title: { fontSize: 16, fontWeight: "700", color: colors.onSurfaceInverse },
  controls: { flexDirection: "row", alignItems: "center", gap: spacing.xs },
  zoom: { color: colors.onSurfaceInverse, minWidth: 48, textAlign: "center", fontVariant: ["tabular-nums"] },
  button: { minWidth: 40, minHeight: 42, paddingHorizontal: spacing.sm, alignItems: "center", justifyContent: "center", borderWidth: 1, borderColor: "#756B79", borderRadius: radius.sm },
  label: { fontSize: 14, color: colors.onSurfaceInverse },
  disabled: { opacity: 0.35 },
  viewport: { flex: 1, minHeight: 0, overflow: "hidden", borderRadius: radius.md, backgroundColor: "#151218", alignItems: "center", justifyContent: "center" },
  status: { alignItems: "center", gap: spacing.sm },
});
