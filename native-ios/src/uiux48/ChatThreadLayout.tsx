import type { ReactNode, Ref } from "react";
import { ScrollView, StyleSheet, View, type LayoutChangeEvent } from "react-native";
import { NuriKeyboardFrame } from "./Primitives";

type Props = {
  embedded?: boolean;
  testID?: string;
  scrollRef?: Ref<ScrollView>;
  dockRef?: Ref<View>;
  dockBottom: number;
  onLayout?: (event: LayoutChangeEvent) => void;
  onScrollLayout?: (event: LayoutChangeEvent) => void;
  onContentSizeChange?: (width: number, height: number) => void;
  children: ReactNode;
  composer: ReactNode;
  overlay?: ReactNode;
};

/** Identical thread geometry for Nuri chat regardless of how its messages are obtained. */
export function ChatThreadLayout({ embedded = false, testID = "chat-content", scrollRef, dockRef, dockBottom, onLayout, onScrollLayout, onContentSizeChange, children, composer, overlay }: Props) {
  const content = <View testID={testID} style={styles.frame} onLayout={onLayout}>
    <ScrollView ref={scrollRef} horizontal={false} directionalLockEnabled alwaysBounceHorizontal={false}
      style={styles.frame} contentContainerStyle={[styles.scroll, embedded ? styles.embedded : null]}
      keyboardShouldPersistTaps="handled" keyboardDismissMode="interactive"
      onLayout={onScrollLayout} onContentSizeChange={onContentSizeChange} testID="chat-scroll">
      {children}
    </ScrollView>
    <View ref={dockRef} collapsable={false} testID="chat-composer-dock"
      style={[styles.dock, { paddingHorizontal: embedded ? 0 : 24, paddingBottom: dockBottom }]}>
      {composer}
    </View>
    {overlay}
  </View>;
  return embedded ? content : <NuriKeyboardFrame>{content}</NuriKeyboardFrame>;
}

const styles = StyleSheet.create({
  frame: { flex: 1, minHeight: 0, width: "100%", minWidth: 0, maxWidth: "100%" },
  scroll: { width: "100%", minWidth: 0, maxWidth: "100%", paddingHorizontal: 24, paddingTop: 8, paddingBottom: 16, gap: 16 },
  embedded: { paddingHorizontal: 0, paddingTop: 0 },
  dock: { width: "100%", alignSelf: "stretch", minWidth: 0, maxWidth: "100%", flexShrink: 0 },
});
