import { useCallback, useEffect, useReducer, useRef, useState } from "react";
import { useFocusEffect } from "expo-router";
import { Pressable, View } from "react-native";
import type { DailyPostCard } from "../api";
import { useAIConsent } from "../useAIConsent";
import { useT, translate } from "../i18n";
import { FinalText } from "../uiuxfinal/Primitives";
import {
  allowVoice, hasVoicePermission, playWebVoice, revokeVoice, stopWebVoice,
  subscribeVoice, webAnnaAvailable, type AnnaRequest,
} from "../webAnna";

type Props = { card?: DailyPostCard };

export function AnnaVoicePanel({ card }: Props) {
  if (!webAnnaAvailable) return null;
  if (card && (!card.id || !card.content_version ||
      !(card.read_aloud_text?.trim() || card.podcast_script?.trim()))) return null;
  return <Panel card={card} />;
}

function Panel({ card }: Props) {
  const { locale } = useT();
  const { state } = useAIConsent();
  const copy = (cn: string, en: string) => locale === "en" ? en : translate(locale, cn);
  const [, update] = useReducer(n => n + 1, 0);
  const own = useRef<AnnaRequest | null>(null);
  const [status, setStatus] = useState<"idle" | "playing" | "done" | "error">("idle");
  useEffect(() => subscribeVoice(update), []);
  const stop = useCallback(() => {
    if (own.current) {
      own.current = null;
      stopWebVoice();
    }
    setStatus("idle");
  }, []);
  useFocusEffect(useCallback(() => stop, [stop]));
  useEffect(() => stop, [stop, state.session, locale, card?.id, card?.content_version]);
  const permitted = hasVoicePermission(state);
  const run = async (request: AnnaRequest) => {
    own.current = request;
    setStatus("playing");
    try {
      const ok = await playWebVoice(request, () => own.current === request);
      if (own.current === request) setStatus(ok ? "done" : "idle");
    } catch {
      if (own.current === request) setStatus("error");
    } finally {
      if (own.current === request) own.current = null;
    }
  };
  const button = (id: string, title: string, action: () => void, light = false) =>
    <Pressable accessibilityRole="button" testID={"anna-" + id} onPress={action}
      style={{ minHeight: 44, paddingHorizontal: 14, alignItems: "center", justifyContent: "center",
        backgroundColor: light ? "#f6eff5" : "#71537e", borderRadius: 22 }}>
      <FinalText size={14} style={{ color: light ? "#684b73" : "#fff", fontWeight: "600" }}>{title}</FinalText>
    </Pressable>;

  const read = (kind: "article" | "podcast", text: string) => {
    if (card?.content_version) void run({ kind, text, locale: card.locale, id: card.id, version: card.content_version });
  };

  return <View testID="anna-panel" style={{ gap: 10, marginVertical: 12, padding: 16, backgroundColor: "#fffaf7", borderRadius: 18 }}>
    <FinalText style={{ fontWeight: "600" }}>{copy("Nuri 的声音", "Nuri’s voice")} · Anna Su</FinalText>
    {state.status !== "allowed" ?
      <FinalText size={14} secondary>{copy("请先在「隐私与 AI」中开启 AI 功能。", "First enable AI in Privacy & AI.")}</FinalText>
    : !permitted ? <>
      <FinalText size={14} secondary>{copy(
        "Nuri 会将你点选朗读的文字发送给 ElevenLabs 合成语音。仅本次网页会话有效，可随时关闭。已发送的请求可能仍会完成。",
        "Nuri sends the text you choose to play to ElevenLabs for speech synthesis. This tab only. You can turn it off anytime; requests already sent may finish.")}</FinalText>
      {button("allow", copy("同意使用 ElevenLabs", "Allow ElevenLabs"), () => { setStatus("idle"); allowVoice(state); })}
    </> : <>
      <View style={{flexDirection:"row",flexWrap:"wrap",gap:8}}>
        {status === "playing" ? button("stop", copy("停止播放", "Stop"), stop) : <>
          {!card && button("preview", copy("试听 Anna Su", "Preview Anna Su"), () => void run({ kind:"preview",locale }))}
          {card?.read_aloud_text?.trim() ? button("read", copy("听全文", "Read aloud"), () => read("article",card.read_aloud_text!)) : null}
          {card?.podcast_script?.trim() ? button("podcast", copy("听播客", "Play podcast"), () => read("podcast",card.podcast_script!)) : null}
        </>}
        {button("revoke", copy("关闭语音", "Disable voice"), () => { stop(); revokeVoice(); }, true)}
      </View>
      <FinalText size={13} accessibilityLiveRegion="polite" secondary>{status === "error" ?
        copy("Anna Su 暂时无法播放。请重试，未切换其他音色。","Anna Su is unavailable. Retry when ready. No other voice was used.")
        : status === "done" ? copy("已播放 · Anna Su","Played · Anna Su")
        : copy("ElevenLabs · 仅本次网页会话","ElevenLabs · This tab only")}</FinalText>
    </>}
  </View>;
}
